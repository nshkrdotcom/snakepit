#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
export MIX_ENV=dev
elixir scripts/check_boundaries.exs
mix deps.get
mix ci
(cd core/snakepit_runtime && mix docs --warnings-as-errors)
mix format --check-formatted
