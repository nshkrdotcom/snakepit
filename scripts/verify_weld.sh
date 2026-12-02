#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
scripts/weld.sh bootstrap
scripts/weld.sh setup
scripts/weld.sh plan --artifact snakepit --format json
scripts/weld.sh project --artifact snakepit --kind full
projection="$(scripts/weld.sh path --artifact snakepit --kind full)"
elixir scripts/check_projection.exs snakepit "$projection"
scripts/weld.sh verify --artifact snakepit --fresh "$@"
