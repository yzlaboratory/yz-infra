#!/usr/bin/env bash
set -euo pipefail

ENV_FILE=${UPTIME_ENV_FILE:-/etc/yz-infra/uptime.env}
[[ -r $ENV_FILE ]] || { echo "missing $ENV_FILE" >&2; exit 1; }

set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

: "${HEALTHCHECK_UPTIME_URL:?HEALTHCHECK_UPTIME_URL is required}"

if curl -fsS --max-time 15 -o /dev/null https://grafana.yzlaboratory.dev/api/health; then
  curl -fsS --max-time 15 "$HEALTHCHECK_UPTIME_URL" >/dev/null
else
  curl -fsS --max-time 15 "${HEALTHCHECK_UPTIME_URL}/fail" >/dev/null || true
  echo "Grafana health check failed" >&2
  exit 1
fi
