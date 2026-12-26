# Native development and release evidence

[Canonical owners](composition_and_packaging.md) define the release graph.
Blitz coordinates workspace checks; documentation belongs to its owning project.

## Native source checks

Install Erlang/OTP and Elixir 1.18 or later, with compatible Hex and Rebar tools.
These scripts do not install system runtimes or bypass restricted networks.

```sh
scripts/check.sh
```

The source check resolves workspace and component dependencies once, checks
formatting, then runs `mix test --warnings-as-errors` in each active project
listed in the root `mix.exs`. Mix compiles in the test
environment; a separate development compile is not needed. Documentation is
built by the Runtime project using its own ExDoc dependency. To generate only
the documentation, run `mix docs --warnings-as-errors` in
`core/snakepit_runtime` after its development dependencies are prepared.
Individual project entry points remain ordinary Mix:

```sh
cd core/snakepit_core
mix deps.get
mix test --warnings-as-errors
```

## Consumer qualification

Use `mix test --warnings-as-errors` in SnakeBridge's `integration/consumer` for the mixed sibling graph.
Check Direct alone for accidental Full edges. For a detached installation,
verify one owner per module and asset, exact source and artifact identity, and
only the selected package closure. Source consumer tests do not qualify an
external registry. No registry server or publication tooling is shipped.
