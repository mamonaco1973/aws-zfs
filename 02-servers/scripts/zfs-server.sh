#!/bin/bash
# ================================================================================
# zfs-server.sh - ZFS file server bootstrap (Ubuntu 26.04, Terraform template)
# --------------------------------------------------------------------------------
#   1. Packages: OpenZFS, NFS server, Samba, AD join tooling, AWS CLI.
#   2. Pool "tank" (raidz1 over the three EBS data disks) and datasets
#      tank/home -> /home and tank/data -> /data.
#   3. Active Directory join (realm join with Samba membership) + SSSD tweaks.
#   4. Samba shares [homes] and [data] with shadow_copy2 ("Previous Versions").
#   5. Seed home directories, permissions, per-user and group quotas.
#   6. Hourly snapshot timer (keeps 24).
#   7. NFS exports - written last, so clients can only mount a finished server.
#
# Markers: /root/userdata.done on success, /root/userdata.failed on error.
# Note: this file is a Terraform templatefile; shell braces are escaped as $${}.
# ================================================================================

set -euo pipefail

LOG=/root/userdata.log
touch "$LOG"
chmod 600 "$LOG"
exec > >(tee -a "$LOG") 2>&1

trap 'rc=$?; echo "ERROR: exit=$rc line=$LINENO cmd=$BASH_COMMAND"; touch /root/userdata.failed; exit $rc' ERR

echo "user-data start: $(date -Is)"
export DEBIAN_FRONTEND=noninteractive

# ------------------------------------------------------------------------------
# 1. Packages
# ------------------------------------------------------------------------------
# NAT paths can be flaky for the first few seconds after boot, so retry.
apt_install() {
  for i in 1 2 3 4 5; do
    apt-get update -y && apt-get install -y "$@" && return 0
    echo "apt attempt $i failed; retrying"; sleep 15
  done
  return 1
}

apt_install zfsutils-linux nfs-kernel-server \
  realmd sssd-ad sssd-tools libnss-sss libpam-sss adcli \
  samba samba-common-bin samba-libs smbclient oddjob oddjob-mkhomedir \
  packagekit krb5-user winbind libpam-winbind libnss-winbind \
  jq git less nano vim

for i in 1 2 3 4 5; do
  snap install aws-cli --classic && break
  echo "aws-cli snap attempt $i failed; retrying"; sleep 15
done
export PATH="$PATH:/snap/bin"

# The ZFS kernel module ships with Ubuntu's kernel; fall back to the extra
# modules package in case this kernel flavour keeps it there.
modprobe zfs || {
  apt_install "linux-modules-extra-$(uname -r)"
  modprobe zfs
}

# Cap the ARC at 1 GiB so Samba, SSSD and nfsd keep room on a 4 GiB host.
echo "options zfs zfs_arc_max=1073741824" > /etc/modprobe.d/zfs.conf
echo 1073741824 > /sys/module/zfs/parameters/zfs_arc_max

# ------------------------------------------------------------------------------
# 2. Pool and datasets
# ------------------------------------------------------------------------------
# Each EBS volume appears as /dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_
# vol<id without the dash>. Attachments happen after boot starts, so wait.
disks=()
for vol in ${volume_ids}; do
  dev="/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_$${vol//-/}"
  for i in $(seq 1 120); do
    [ -e "$dev" ] && break
    sleep 5
  done
  [ -e "$dev" ] || { echo "ERROR: $dev never appeared"; false; }
  echo "Found data disk $vol at $dev -> $(readlink -f "$dev")"
  disks+=("$dev")
done

zpool create -f \
  -o ashift=12 \
  -O compression=zstd \
  -O xattr=sa \
  -O dnodesize=auto \
  -O acltype=posixacl \
  -O atime=off \
  -O mountpoint=none \
  -O canmount=off \
  tank raidz1 "$${disks[@]}"

# tank/home replaces /home. Carry over anything the image put there
# (the default ubuntu user) before mounting the dataset on top.
mv /home /home.orig
zfs create -o mountpoint=/home tank/home
cp -a /home.orig/. /home/
rm -rf /home.orig

zfs create -o mountpoint=/data tank/data

zpool status tank
zfs list -o name,used,avail,compression,mountpoint

# ------------------------------------------------------------------------------
# 3. Active Directory join
# ------------------------------------------------------------------------------
secretValue="$(aws secretsmanager get-secret-value --secret-id "${admin_secret}" \
  --query SecretString --output text)"

admin_password="$(echo "$secretValue" | jq -r '.password')"
admin_username="$(echo "$secretValue" | jq -r '.username' | sed 's/.*\\//')"

echo -e "$admin_password" | /usr/sbin/realm join --membership-software=samba \
  -U "$admin_username" "${domain_fqdn}" --verbose

sed -i 's/PasswordAuthentication no/PasswordAuthentication yes/g' \
  /etc/ssh/sshd_config.d/60-cloudimg-settings.conf

sed -i 's/use_fully_qualified_names = True/use_fully_qualified_names = False/g' \
  /etc/sssd/sssd.conf
sed -i 's/ldap_id_mapping = True/ldap_id_mapping = False/g' \
  /etc/sssd/sssd.conf
sed -i 's|fallback_homedir = /home/%u@%d|fallback_homedir = /home/%u|' \
  /etc/sssd/sssd.conf
sed -i -e 's/^access_provider *= *.*/access_provider = simple/' \
  /etc/sssd/sssd.conf

pam-auth-update --enable mkhomedir
systemctl restart ssh

# ------------------------------------------------------------------------------
# 4. Samba
# ------------------------------------------------------------------------------
machine_name="$(testparm -s --parameter-name='netbios name' 2>/dev/null)"
echo "Machine account NetBIOS name: $${machine_name}"
[ -n "$${machine_name}" ]

systemctl stop sssd

cat <<EOT > /etc/samba/smb.conf
[global]
workgroup = ${netbios}
security = ads
realm = ${realm}
#netbios

kerberos method = secrets and keytab

# Performance tuning
strict sync = no
sync always = no
aio read size = 1
aio write size = 1
use sendfile = yes

passdb backend = tdbsam

# No printers on a file server
load printers = no
printing = bsd
printcap name = /dev/null
disable spoolss = yes

template homedir = /home/%U
template shell = /bin/bash

create mask = 0770
force create mode = 0770
directory mask = 0770
force group = ${force_group}

# Keyed by the workgroup, not the realm: Samba ignores an idmap domain it
# does not recognise and falls back to tdb, giving AD users UIDs 1-9999.
idmap config ${netbios} : backend = sss
idmap config ${netbios} : range = 10000-1999999999
idmap config * : backend = tdb
idmap config * : range = 1-9999

min domain uid = 0
winbind use default domain = yes
winbind normalize names = yes
winbind refresh tickets = yes
winbind offline logon = yes
winbind enum groups = yes
winbind enum users = yes
winbind cache time = 30
idmap cache time = 60

# ZFS snapshots appear in Windows Explorer under "Previous Versions".
# Names come from /usr/local/sbin/zfs-auto-snapshot.sh (UTC timestamps).
vfs objects = shadow_copy2
shadow:snapdir = .zfs/snapshot
shadow:sort = desc
shadow:format = auto-%Y.%m.%d-%H.%M
shadow:localtime = no

[homes]
comment = Home Directories (ZFS tank/home)
browseable = No
read only = No
inherit acls = Yes

[data]
comment = Shared data (ZFS tank/data)
path = /data
read only = No
guest ok = No
EOT

# NetBIOS name: keep the one realm join registered the machine account
# under (read before smb.conf is replaced). Renaming it leaves winbind with
# no machine secret, and every SMB sign-in fails NT_STATUS_NO_LOGON_SERVERS.
sed -i "s/#netbios/netbios name = $${machine_name}/g" /etc/samba/smb.conf

cat <<EOT > /etc/nsswitch.conf
passwd:     files sss winbind
group:      files sss winbind
automount:  files sss winbind
shadow:     files sss winbind
hosts:      files dns myhostname
networks:   files
protocols:  files
rpc:        files
services:   files sss
netgroup:   files sss
EOT

testparm -s > /dev/null
systemctl restart winbind smbd nmbd sssd

# ------------------------------------------------------------------------------
# 5. Homes, permissions, quotas
# ------------------------------------------------------------------------------
echo "%linux-admins ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/10-linux-admins
chmod 440 /etc/sudoers.d/10-linux-admins

sed -i 's/^\(\s*HOME_MODE\s*\)[0-9]\+/\10700/' /etc/login.defs

# Wait until SSSD can resolve the domain users before touching them.
for i in $(seq 1 30); do
  id jsmith >/dev/null 2>&1 && getent group ${force_group} >/dev/null && break
  echo "waiting for SSSD to resolve AD users ($i)"; sleep 10
done

# Seed the lab users' home directories (pam_mkhomedir runs on su).
for u in rpatel jsmith akumar edavis; do
  su -c "exit" "$u"
  zfs set "userquota@$u=5G" tank/home
done
chmod 700 /home/* || true

# Shared area: group-owned, setgid so new files keep the group over NFS too.
chown root:${force_group} /data
chmod 2770 /data
zfs set "groupquota@${force_group}=20G" tank/data

cd /data
git clone https://github.com/mamonaco1973/aws-zfs.git \
  || echo "WARN: could not clone aws-zfs into /data"
if [ -d aws-zfs ]; then
  chgrp -R ${force_group} aws-zfs
  chmod -R 775 aws-zfs
fi
cd /

# ------------------------------------------------------------------------------
# 6. Hourly snapshots
# ------------------------------------------------------------------------------
cat <<'EOT' > /usr/local/sbin/zfs-auto-snapshot.sh
#!/bin/bash
# Recursive snapshot of pool "tank", named for Samba shadow_copy2, keep 24.
set -euo pipefail
KEEP=24
zfs snapshot -r "tank@auto-$(date -u +%Y.%m.%d-%H.%M)"
for ds in $(zfs list -H -o name -r tank); do
  zfs list -H -t snapshot -o name -s creation -d 1 "$ds" \
    | { grep '@auto-' || true; } \
    | head -n "-$KEEP" \
    | xargs -r -n1 zfs destroy
done
EOT
chmod 755 /usr/local/sbin/zfs-auto-snapshot.sh

cat <<'EOT' > /etc/systemd/system/zfs-auto-snapshot.service
[Unit]
Description=Hourly ZFS snapshot of pool tank

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/zfs-auto-snapshot.sh
EOT

cat <<'EOT' > /etc/systemd/system/zfs-auto-snapshot.timer
[Unit]
Description=Run zfs-auto-snapshot hourly

[Timer]
OnCalendar=hourly
Persistent=true

[Install]
WantedBy=timers.target
EOT

systemctl daemon-reload
systemctl enable --now zfs-auto-snapshot.timer
/usr/local/sbin/zfs-auto-snapshot.sh

# ------------------------------------------------------------------------------
# 7. NFS exports (last: clients retry until these exist)
# ------------------------------------------------------------------------------
# /home: no_root_squash so pam_mkhomedir on clients can create new homes.
# /data: root_squash; group mcloud-users owns it, root on a client does not.
cat <<EOT > /etc/exports
/home ${vpc_cidr}(rw,sync,no_subtree_check,no_root_squash,sec=sys,fsid=1)
/data ${vpc_cidr}(rw,sync,no_subtree_check,root_squash,sec=sys,fsid=2)
EOT

systemctl enable nfs-server
systemctl restart nfs-server
exportfs -ra
exportfs -v

touch /root/userdata.done
echo "user-data complete: $(date -Is)"
