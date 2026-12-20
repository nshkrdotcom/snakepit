#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
python3 scripts/check_toolchain.py source
export MIX_ENV=dev
elixir scripts/check_boundaries.exs
mix deps.get
mix ci
mix docs
mix format --check-formatted
