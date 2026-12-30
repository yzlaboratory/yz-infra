#!/usr/bin/env bash
# vendor-harden.sh — sync/verify host/harden.sh from yzlaboratory/yz-host.
#
# Usage:
#   scripts/vendor-harden.sh                 # sync host/harden.sh to host/harden.version
#   scripts/vendor-harden.sh --check         # fail if host/harden.sh drifted (CI)
#   scripts/vendor-harden.sh --update v1.2.3 # bump host/harden.version and vendor it
#
# The downloaded file is verified against yz-host's published harden.sh.sha256
# before it is written. Requires network access to raw.githubusercontent.com.
set -euo pipefail

REPO=yzlaboratory/yz-host
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
VERSION_FILE="$ROOT/host/harden.version"
TARGET="$ROOT/host/harden.sh"

mode=sync
version=""
case "${1:-}" in
  "") ;;
  --check)
    mode=check
    ;;
  --update)
    mode=update
    version=${2:-}
    [[ -n $version ]] || {
      echo "usage: $0 --update vX.Y.Z" >&2
      exit 2
    }
    ;;
  -h | --help)
    sed -n '2,9p' "$0"
    exit 0
    ;;
  *)
    echo "unknown argument: $1" >&2
    exit 2
    ;;
esac

if [[ $mode == update ]]; then
  [[ $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || {
    echo "version must look like v1.2.3" >&2
    exit 2
  }
elif [[ -r $VERSION_FILE ]]; then
  version=$(tr -d '[:space:]' < "$VERSION_FILE")
else
  echo "missing $VERSION_FILE" >&2
  exit 1
fi
[[ -n $version ]] || {
  echo "empty version in $VERSION_FILE" >&2
  exit 1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

base="https://raw.githubusercontent.com/${REPO}/${version}"
curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 --retry-delay 2 "${base}/harden.sh" -o "$tmp/harden.sh"
curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 --retry-delay 2 "${base}/harden.sh.sha256" -o "$tmp/harden.sh.sha256"

expected=$(awk 'NR==1 {print $1}' "$tmp/harden.sh.sha256")
if command -v sha256sum >/dev/null 2>&1; then
  actual=$(sha256sum "$tmp/harden.sh" | awk '{print $1}')
else
  actual=$(shasum -a 256 "$tmp/harden.sh" | awk '{print $1}')
fi
[[ -n $expected && $actual == "$expected" ]] || {
  echo "checksum mismatch for yz-host ${version}" >&2
  exit 1
}

case $mode in
  check)
    if ! cmp -s "$TARGET" "$tmp/harden.sh"; then
      echo "host/harden.sh is out of sync with yz-host ${version}" >&2
      echo "run scripts/vendor-harden.sh (or --update <version>) and commit" >&2
      exit 1
    fi
    echo "host/harden.sh matches yz-host ${version}"
    ;;
  update)
    printf '%s\n' "$version" > "$VERSION_FILE"
    install -m 0755 "$tmp/harden.sh" "$TARGET"
    echo "updated host/harden.sh to yz-host ${version}"
    ;;
  sync)
    install -m 0755 "$tmp/harden.sh" "$TARGET"
    echo "synced host/harden.sh to yz-host ${version}"
    ;;
  *)
    echo "unknown mode: $mode" >&2
    exit 1
    ;;
esac
