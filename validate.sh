#!/bin/bash
# ==============================================================================
# validate.sh - ZFS + Active Directory lab validation
# ------------------------------------------------------------------------------
# Purpose:
#   Waits for both Linux hosts to finish their user data, then checks, over
#   SSM Run Command:
#
#     zfs-server
#       1. Pool "tank" is ONLINE, raidz1 over the three EBS disks
#       2. tank/home and tank/data are mounted
#       3. NFS exports /home and /data
#       4. Samba shares [homes] and [data]
#       5. Hourly snapshots exist, jsmith's 5G quota is set
#
#     nfs-client
#       6. /home and /data are NFSv4 mounts from zfs-server
#       7. A file jsmith writes over NFS reads back over SMB
#       8. A file jsmith writes over SMB reads back over NFS, owned by jsmith
#
#   Then prints the quick-start endpoints.
#
# Requirements:
#   - AWS CLI authenticated, jq.
# ==============================================================================

set -uo pipefail

export AWS_DEFAULT_REGION="us-east-1"

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------
instance_field() {
  # instance_field <Name tag> <query field>
  aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=$1" "Name=instance-state-name,Values=running" \
    --query "Reservations[].Instances[].$2" --output text | xargs
}

ssm_run() {
  # ssm_run <instance id> <script> -> stdout of the script
  local id="$1" script="$2" params cid
  params=$(jq -nc --arg s "${script}" '{commands: [$s]}')
  cid=$(aws ssm send-command --instance-ids "${id}" \
    --document-name AWS-RunShellScript --parameters "${params}" \
    --query Command.CommandId --output text) || return 1
  aws ssm wait command-executed --command-id "${cid}" --instance-id "${id}" 2>/dev/null
  aws ssm get-command-invocation --command-id "${cid}" --instance-id "${id}" \
    --query StandardOutputContent --output text
}

wait_ready() {
  # wait_ready <Name tag> <instance id>: SSM online, then user data finished
  local name="$1" id="$2" state=""
  echo "NOTE: Waiting for ${name} (${id}) to finish its user data..."
  for i in $(seq 1 90); do
    online=$(aws ssm describe-instance-information \
      --filters "Key=InstanceIds,Values=${id}" \
      --query "InstanceInformationList[0].PingStatus" --output text 2>/dev/null)
    if [[ "${online}" == "Online" ]]; then
      state=$(ssm_run "${id}" 'if [ -f /root/userdata.done ]; then echo done;
        elif [ -f /root/userdata.failed ]; then echo failed; else echo running; fi')
      [[ "${state}" == "done" || "${state}" == "failed" ]] && break
    fi
    sleep 20
  done
  if [[ "${state}" != "done" ]]; then
    echo "ERROR: ${name} user data ${state:-did not finish}; see /root/userdata.log"
    return 1
  fi
}

PASS=0
FAIL=0

result() {
  # result <ok 0|1> <label> <detail>
  if [[ "$1" -eq 0 ]]; then
    PASS=$((PASS + 1)); printf "  PASS  %-32s %s\n" "$2" "$3"
  else
    FAIL=$((FAIL + 1)); printf "  FAIL  %-32s %s\n" "$2" "$3"
  fi
}

field() { sed -n "s/^$1=//p" <<< "$2" | head -1; }

# ------------------------------------------------------------------------------
# Lookups
# ------------------------------------------------------------------------------
zfs_id=$(instance_field "zfs-server" InstanceId)
zfs_dns=$(instance_field "zfs-server" PrivateDnsName)
client_id=$(instance_field "nfs-client" InstanceId)
client_dns=$(instance_field "nfs-client" PublicDnsName)
windows_dns=$(instance_field "windows-ad-admin" PublicDnsName)

if [[ -z "${zfs_id}" || -z "${client_id}" ]]; then
  echo "ERROR: zfs-server or nfs-client is not running. Run ./apply.sh first."
  exit 1
fi

wait_ready "zfs-server" "${zfs_id}" || exit 1
wait_ready "nfs-client" "${client_id}" || exit 1

# ------------------------------------------------------------------------------
# zfs-server checks
# ------------------------------------------------------------------------------
server_out=$(ssm_run "${zfs_id}" '
echo "health=$(zpool list -H -o health tank)"
echo "vdev=$(zpool status tank | awk "/raidz1/{print \$1; exit}")"
echo "disks=$(zpool status -P tank | grep -c /dev/disk/by-id/nvme-Amazon)"
echo "mounted=$(zfs get -H -o value mounted tank/home tank/data | xargs)"
echo "exports=$(exportfs | grep -oE "^/[^ ]+" | sort | xargs)"
echo "shares=$(testparm -s 2>/dev/null | grep -oE "^\[[a-z]+\]" | grep -v global | xargs)"
echo "snapshots=$(zfs list -H -t snapshot -o name | grep -c @auto-)"
echo "quota=$(zfs get -H -o value userquota@jsmith tank/home)"
')

echo ""
echo "NOTE: zfs-server checks"
v=$(field health "${server_out}")
[[ "${v}" == "ONLINE" ]]; result $? "pool tank health" "${v}"
v="$(field vdev "${server_out}") x $(field disks "${server_out}") disks"
[[ "${v}" == raidz1-0\ x\ 3\ disks ]]; result $? "pool layout" "${v}"
v=$(field mounted "${server_out}")
[[ "${v}" == "yes yes" ]]; result $? "tank/home + tank/data mounted" "${v}"
v=$(field exports "${server_out}")
[[ "${v}" == "/data /home" ]]; result $? "NFS exports" "${v}"
v=$(field shares "${server_out}")
[[ "${v}" == *"[homes]"* && "${v}" == *"[data]"* ]]; result $? "SMB shares" "${v}"
v=$(field snapshots "${server_out}")
[[ "${v:-0}" -ge 1 ]]; result $? "auto snapshots" "${v} snapshot(s)"
v=$(field quota "${server_out}")
[[ "${v}" == "5G" ]]; result $? "jsmith quota on tank/home" "${v}"

# ------------------------------------------------------------------------------
# nfs-client checks: NFS <-> SMB round trip as jsmith
# ------------------------------------------------------------------------------
# root_squash: client root cannot look inside /data (2770), so every NFS
# access runs as jsmith. smbclient reads jsmith's password from $PASSWD.
client_script="S=${zfs_dns}
$(cat <<'EOS'
F=zfs-validate-$$.txt
as_jsmith() { su -s /bin/bash -c "$1" jsmith; }
echo "home_fs=$(findmnt -n -o FSTYPE,SOURCE /home | xargs)"
echo "data_fs=$(findmnt -n -o FSTYPE,SOURCE /data | xargs)"
PASSWD=$(/snap/bin/aws secretsmanager get-secret-value \
  --secret-id jsmith_ad_credentials_zfs --query SecretString --output text | jq -r .password)
export PASSWD
TOKEN="nfs-to-smb-$(date +%s)"
as_jsmith "echo $TOKEN > /data/$F"
echo "token=$TOKEN"
echo "smb_read=$(smbclient "//$S/data" -U jsmith -W MCLOUD -c "get $F -" 2>/dev/null | head -1)"
echo smb-to-nfs > "/tmp/$F.smb"
smbclient "//$S/data" -U jsmith -W MCLOUD -c "put /tmp/$F.smb $F.smb" >/dev/null 2>&1
echo "nfs_read=$(as_jsmith "cat /data/$F.smb" 2>/dev/null)"
echo "smb_owner=$(as_jsmith "stat -c %U /data/$F.smb" 2>/dev/null)"
as_jsmith "rm -f /data/$F /data/$F.smb"
rm -f "/tmp/$F.smb"
EOS
)"
client_out=$(ssm_run "${client_id}" "${client_script}")

echo ""
echo "NOTE: nfs-client checks"
v=$(field home_fs "${client_out}")
[[ "${v}" == "nfs4 ${zfs_dns}:/home" ]]; result $? "/home over NFSv4" "${v}"
v=$(field data_fs "${client_out}")
[[ "${v}" == "nfs4 ${zfs_dns}:/data" ]]; result $? "/data over NFSv4" "${v}"
token=$(field token "${client_out}")
v=$(field smb_read "${client_out}")
[[ -n "${token}" && "${v}" == "${token}" ]]; result $? "NFS write -> SMB read" "${v:-<empty>}"
v=$(field nfs_read "${client_out}")
[[ "${v}" == "smb-to-nfs" ]]; result $? "SMB write -> NFS read" "${v:-<empty>}"
v=$(field smb_owner "${client_out}")
[[ "${v}" == "jsmith" ]]; result $? "SMB file owner seen over NFS" "${v:-<empty>}"

# ------------------------------------------------------------------------------
# Quick Start Output
# ------------------------------------------------------------------------------
lines=(
  "NOTE: Windows RDP Host FQDN: ${windows_dns:-<not found>}"
  "NOTE: Linux SSH Host FQDN:   ${client_dns:-<not found>}"
  "NOTE: ZFS Server (private):  ${zfs_dns}"
  "NOTE: SMB data share:        \\\\${zfs_dns}\\data"
  "NOTE: Checks passed:         ${PASS}/$((PASS + FAIL))"
)
width=40
for l in "${lines[@]}"; do (( ${#l} > width )) && width=${#l}; done
rule=$(printf '=%.0s' $(seq 1 "${width}"))

echo ""
echo "${rule}"
echo "ZFS + Active Directory - Validation"
echo "${rule}"
printf '%s\n' "${lines[@]}"
echo "${rule}"
echo ""

[[ "${FAIL}" -eq 0 ]]
