# Native development and release evidence

[Canonical owners](composition_and_packaging.md) define the release graph.
Keep Blitz and documentation tooling at the workspace root.

## Native source checks

Install Erlang/OTP and Elixir 1.18 or later, with compatible Hex and Rebar tools.
These scripts do not install system runtimes or bypass restricted networks.

```sh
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

Use `mix test --warnings-as-errors` in SnakeBridge's `integration/consumer` for the mixed sibling graph.
Check Direct alone for accidental Full edges. For a detached installation,
verify one owner per module and asset, exact source and artifact identity, and
only the selected package closure. Source consumer tests do not qualify an
external registry. No registry server or publication tooling is shipped.
