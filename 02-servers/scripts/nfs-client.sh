#!/bin/bash
# ================================================================================
# nfs-client.sh - NFS client bootstrap (Ubuntu 26.04, Terraform template)
# --------------------------------------------------------------------------------
#   1. Packages: AD join tooling, NFS client, smbclient, AWS CLI.
#   2. Active Directory join (realm join) + SSSD tweaks for SSH logins.
#   3. Wait for zfs-server's exports, then mount /home and /data over NFSv4.
#   4. Sudo for linux-admins, private home directories.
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
apt_install() {
  for i in 1 2 3 4 5; do
    apt-get update -y && apt-get install -y "$@" && return 0
    echo "apt attempt $i failed; retrying"; sleep 15
  done
  return 1
}

apt_install realmd sssd-ad sssd-tools libnss-sss libpam-sss adcli \
  samba-common-bin oddjob oddjob-mkhomedir packagekit krb5-user \
  nfs-common smbclient jq less nano vim

for i in 1 2 3 4 5; do
  snap install aws-cli --classic && break
  echo "aws-cli snap attempt $i failed; retrying"; sleep 15
done
export PATH="$PATH:/snap/bin"

# ------------------------------------------------------------------------------
# 2. Active Directory join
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
systemctl restart sssd ssh

# ------------------------------------------------------------------------------
# 3. NFS mounts from zfs-server
# ------------------------------------------------------------------------------
# The server writes /etc/exports as its last step, so a successful mount
# means the pool, the domain join and the home directories are all ready.
cat <<EOT >> /etc/fstab
${zfs_server}:/home /home nfs4 rw,hard,noatime,_netdev 0 0
${zfs_server}:/data /data nfs4 rw,hard,noatime,_netdev 0 0
EOT
mkdir -p /data
systemctl daemon-reload

for i in $(seq 1 120); do
  timeout 60 mount /home && break
  echo "waiting for ${zfs_server}:/home ($i)"; sleep 15
done
mountpoint -q /home || { echo "ERROR: /home never mounted"; false; }
mount /data

df -hT /home /data

# ------------------------------------------------------------------------------
# 4. Sudo and home directory policy
# ------------------------------------------------------------------------------
echo "%linux-admins ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/10-linux-admins
chmod 440 /etc/sudoers.d/10-linux-admins

sed -i 's/^\(\s*HOME_MODE\s*\)[0-9]\+/\10700/' /etc/login.defs

touch /root/userdata.done
echo "user-data complete: $(date -Is)"
