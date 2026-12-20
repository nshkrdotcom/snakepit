#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  publish|hex.publish|release) echo "Flat Full is a fixture. Mixed ownership qualification is pending." >&2; exit 2 ;;
esac
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
python3 scripts/check_toolchain.py source >&2
export MIX_ENV=dev
if [[ "${1:-}" == bootstrap ]]; then
  shift
  exec mix deps.get "$@"
fi
if [[ $# -eq 0 ]]; then
  printf '%s\n' 'Usage: scripts/weld.sh bootstrap | <real Weld command> [arguments]' >&2
  exit 2
fi
exec mix weld "$@" --root "$repo_root"
