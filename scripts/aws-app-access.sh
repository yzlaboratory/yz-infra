#!/usr/bin/env bash
set -euo pipefail

REGION=${AWS_REGION:-eu-central-1}
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
SSM_KEY_ALIAS=${SSM_KEY_ALIAS:-alias/aws/ssm}
APP_PATTERN='^[a-z0-9][a-z0-9-]*$'
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
POLICY_DIR=${POLICY_DIR:-${SCRIPT_DIR}/policies}

usage() {
  cat >&2 <<'EOF'
usage:
  aws-app-access.sh provision <app> <prefix> [host]
  aws-app-access.sh rotate <app> <host>
  aws-app-access.sh install <app> <host> <credentials-file>

host is an ssh destination, for example deploy@100.89.17.51.
EOF
  exit 2
}

require() {
  local command_name=$1
  command -v "$command_name" >/dev/null 2>&1 || { echo "missing $command_name" >&2; exit 1; }
}

validate_app() {
  local app=$1
  [[ $app =~ $APP_PATTERN ]] || { echo "invalid app name: $app" >&2; exit 1; }
}

validate_prefix() {
  local prefix=$1
  [[ $prefix =~ ^/[a-z0-9/_-]+$ ]] || { echo "invalid prefix: $prefix" >&2; exit 1; }
  [[ $prefix != */ ]] || { echo "prefix must not end with /: $prefix" >&2; exit 1; }
}

policy_document() {
  local prefix=$1
  local key_arn=$2
  cat <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "ssm:GetParameter",
        "ssm:GetParameters",
        "ssm:GetParametersByPath",
        "ssm:PutParameter"
      ],
      "Resource": [
        "arn:aws:ssm:${REGION}:${ACCOUNT}:parameter${prefix}",
        "arn:aws:ssm:${REGION}:${ACCOUNT}:parameter${prefix}/*"
      ]
    },
    {
      "Effect": "Allow",
      "Action": [
        "kms:Decrypt",
        "kms:Encrypt"
      ],
      "Resource": "${key_arn}",
      "Condition": {
        "StringEquals": {
          "kms:ViaService": "ssm.${REGION}.amazonaws.com"
        }
      }
    }
  ]
}
EOF
}

credentials_file() {
  local id=$1
  local secret=$2
  local file
  file=$(mktemp)
  chmod 0600 "$file"
  printf '[default]\naws_access_key_id = %s\naws_secret_access_key = %s\n' "$id" "$secret" > "$file"
  printf '%s' "$file"
}

install_credentials() {
  local app=$1
  local host=$2
  local file=$3
  local remote="/tmp/yz-aws-${app}.credentials"
  scp -q "$file" "${host}:${remote}"
  ssh "$host" "sudo install -d -m 0750 -o root -g deploy /etc/yz-infra/aws && sudo install -m 0640 -o root -g deploy '${remote}' '/etc/yz-infra/aws/${app}.credentials' && rm -f '${remote}'"
}

create_credentials() {
  local user=$1
  local response id secret
  response=$(aws iam create-access-key --user-name "$user")
  id=$(jq -r '.AccessKey.AccessKeyId // empty' <<<"$response")
  secret=$(jq -r '.AccessKey.SecretAccessKey // empty' <<<"$response")
  [[ -n $id && -n $secret ]] || { echo "could not create access key for ${user}" >&2; exit 1; }
  credentials_file "$id" "$secret"
}

restart_app() {
  local app=$1
  local host=$2
  local service=${SERVICE:-$app}
  local image=${IMAGE_REF:-}
  validate_app "$service"
  if [[ -z $image ]]; then
    image=$(ssh "$host" "cd '/srv/apps/${app}' && docker compose -p '${app}' ps -q '${service}' | head -n1 | xargs -r docker inspect -f '{{.Config.Image}}'")
  fi
  if [[ -z $image ]]; then
    echo "could not determine image for ${app}/${service}" >&2
    return 1
  fi
  if ! ssh "$host" "cd '/srv/apps/${app}' && IMAGE_REF='${image}' docker compose -p '${app}' up -d --force-recreate --no-deps '${service}'"; then
    echo "failed to restart ${app}/${service}" >&2
    return 1
  fi
  if [[ -n ${HEALTH_URL:-} ]]; then
    require curl
    for _ in $(seq 1 24); do
      if curl -fsS --max-time 10 "$HEALTH_URL" >/dev/null; then
        return 0
      fi
      sleep 5
    done
    echo "health check failed: $HEALTH_URL" >&2
    return 1
  fi
}

cmd_provision() {
  local app=$1
  local prefix=$2
  local host=${3:-}
  validate_app "$app"
  validate_prefix "$prefix"
  local user="yz-ssm-${app}"
  local key_arn policy file
  key_arn=$(aws kms describe-key --key-id "$SSM_KEY_ALIAS" --query 'KeyMetadata.Arn' --output text)
  if ! aws iam get-user --user-name "$user" >/dev/null 2>&1; then
    aws iam create-user --user-name "$user" --path /system/ >/dev/null
  fi
  policy=$(mktemp)
  policy_document "$prefix" "$key_arn" > "$policy"
  if [[ -f "${POLICY_DIR}/${app}.json" ]]; then
    jq --slurpfile extra "${POLICY_DIR}/${app}.json" '.Statement += $extra[0].Statement' "$policy" > "${policy}.merged"
    mv "${policy}.merged" "$policy"
  fi
  aws iam put-user-policy --user-name "$user" --policy-name "yz-ssm-${app}" --policy-document "file://${policy}"
  rm -f "$policy"
  file=$(create_credentials "$user")
  if [[ -n $host ]]; then
    install_credentials "$app" "$host" "$file"
    rm -f "$file"
    echo "installed /etc/yz-infra/aws/${app}.credentials on ${host}"
  else
    echo "$file"
  fi
}

cmd_rotate() {
  local app=$1
  local host=$2
  validate_app "$app"
  local user="yz-ssm-${app}"
  local -a old_ids=()
  local -a stale_ids=()
  local file old
  read -ra stale_ids <<<"$(aws iam list-access-keys --user-name "$user" --query 'AccessKeyMetadata[?Status==`Inactive`].AccessKeyId' --output text)"
  for old in "${stale_ids[@]}"; do
    aws iam delete-access-key --user-name "$user" --access-key-id "$old"
  done
  read -ra old_ids <<<"$(aws iam list-access-keys --user-name "$user" --query 'AccessKeyMetadata[?Status==`Active`].AccessKeyId' --output text)"
  if [[ ${#old_ids[@]} -ge 2 ]]; then
    echo "user ${user} already has two active access keys" >&2
    exit 1
  fi
  file=$(create_credentials "$user")
  install_credentials "$app" "$host" "$file"
  rm -f "$file"
  if ! restart_app "$app" "$host"; then
    echo "restart or health check failed; re-enabling old keys" >&2
    for old in "${old_ids[@]}"; do
      aws iam update-access-key --user-name "$user" --access-key-id "$old" --status Active
    done
    exit 1
  fi
  for old in "${old_ids[@]}"; do
    aws iam update-access-key --user-name "$user" --access-key-id "$old" --status Inactive
  done
  echo "rotated ${app}"
}

cmd_install() {
  local app=$1
  local host=$2
  local file=$3
  validate_app "$app"
  [[ -f $file ]] || { echo "missing credentials file: $file" >&2; exit 1; }
  install_credentials "$app" "$host" "$file"
}

[[ $# -ge 1 ]] || usage
require aws
require jq
require ssh
require scp
case $1 in
  provision)
    [[ $# -ge 3 && $# -le 4 ]] || usage
    shift
    cmd_provision "$@"
    ;;
  rotate)
    [[ $# -eq 3 ]] || usage
    shift
    cmd_rotate "$@"
    ;;
  install)
    [[ $# -eq 4 ]] || usage
    shift
    cmd_install "$@"
    ;;
  *)
    usage
    ;;
esac
