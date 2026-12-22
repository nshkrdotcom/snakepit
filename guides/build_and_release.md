# Native development and release evidence

[Canonical owners](composition_and_packaging.md) define the release graph.
Keep Blitz and documentation tooling at the workspace root.

## Native source checks

Install Erlang/OTP and Elixir 1.18 or later, with compatible Hex and Rebar tools.
These scripts do not install system runtimes or bypass restricted networks.

```sh
python3 scripts/check_toolchain.py source
scripts/check.sh
```

The source check runs `mix deps.get` at the tooling root,
then uses Blitz for each project's dependency resolution, compilation with
warnings as errors, and native tests; formatting is checked after the other gates. `mix docs` resolves the composition
project's dependencies before its ExDoc build. Pure component projects need no
ExDoc runtime dependency. Individual project entry points remain ordinary Mix:

```sh
cd core/snakepit_core
mix deps.get
mix compile --warnings-as-errors
mix test --warnings-as-errors
```

## Consumer qualification

Use SnakeBridge's `scripts/check_consumer.sh` for the mixed sibling graph.
Before publishing, resolve the same four roots from a signed isolated registry
with `scripts/check_hex_consumer.sh URL PUBLIC_KEY ARCHIVE_DIRECTORY`. Require
one owner per module and asset, matching archive bytes and a detached consumer
without source paths. Check Direct alone separately for accidental Full edges.
These are pending gates. No Hex producer or publication is enabled here.

