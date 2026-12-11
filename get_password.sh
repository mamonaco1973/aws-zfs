#!/bin/bash
# ==============================================================================
# get_password.sh - print lab credentials from Secrets Manager
# ------------------------------------------------------------------------------
# Usage:
#   ./get_password.sh <user>     print that user's password
#   ./get_password.sh            print every lab username and password
#
# Users:
#   jsmith, edavis, rpatel, akumar   AD users (<user>_ad_credentials_zfs)
#   admin                            AD "Admin" domain admin
#                                    (admin_ad_credentials_zfs)
# ==============================================================================

set -euo pipefail

export AWS_DEFAULT_REGION="us-east-1"

USERS=(admin jsmith edavis rpatel akumar)

secret_value() {
  aws secretsmanager get-secret-value --secret-id "$1_ad_credentials_zfs" \
    --query SecretString --output text
}

if [[ $# -eq 0 ]]; then
  for user in "${USERS[@]}"; do
    if json="$(secret_value "${user}" 2>/dev/null)"; then
      printf "%-20s %s\n" "$(jq -r .username <<<"${json}")" \
        "$(jq -r .password <<<"${json}")"
    else
      printf "%-20s %s\n" "${user}" "(not found)"
    fi
  done
  exit 0
fi

user="$1"
if [[ ! " ${USERS[*]} " == *" ${user} "* ]]; then
  echo "ERROR: Unknown user '${user}'. Known users: ${USERS[*]}" >&2
  exit 1
fi

secret_value "${user}" | jq -r .password
