<div align="center">
  <img src="assets/snakepit-225.png" alt="Snakepit Logo" width="225" height="225">
</div>

[![Hex Version](https://img.shields.io/hexpm/v/snakepit.svg)](https://hex.pm/packages/snakepit)
[![Hex Docs](https://img.shields.io/badge/hex-docs-lightgreen.svg)](https://hexdocs.pm/snakepit)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](https://opensource.org/licenses/MIT)
[![Elixir](https://img.shields.io/badge/Elixir-1.18%2B-purple.svg)](https://elixir-lang.org)

# Snakepit

Snakepit is the execution layer for calling external code from Elixir. It decides whether a request can run, sends it to the selected guest and reports what is known about the outcome. [SnakeBridge](https://github.com/nshkrdotcom/snakebridge) supplies generated Python and Rust bindings. [Sub](https://github.com/nshkrdotcom/sub) manages the native processes.

**Development status** — We are proving the execution and recovery contracts on Linux and Windows. The current source is for development and evaluation. The badges point to published packages and documentation from earlier releases.

## Start here

The [contract consumer](guides/contract_development.md) exercises admission, settlement and ownership without starting a foreign guest. With Elixir 1.18 or later and Hex, run these commands from the Snakepit root.

```sh
cd integration/contracts
mix deps.get --check-locked
mix test --warnings-as-errors --seed 41
```

For the full path, keep `snakepit`, `snakebridge` and `sub_pinned` as sibling checkouts. Create the isolated Sub source checkout once from the parent directory.

```sh
git clone --depth 1 --revision=4393df4da7881365329800460dd6498f24b27b7e https://github.com/nshkrdotcom/sub.git sub_pinned
```

Follow the [example prerequisites](https://github.com/nshkrdotcom/snakebridge/tree/main/examples#prerequisites) for uv, Cargo and the native toolchain. From the Snakepit root on Linux or WSL, run

```sh
../snakebridge/examples/run_all.sh
```

On Windows, run `elixir.bat examples/run.exs` from SnakeBridge in the signed development session. The examples render Markdown through real Python and Rust libraries, first with one client and then with three independent clients. Each client owns a persistent guest.

## The execution model

A request identifies an approved operation, its inputs and a budget. The application selects a target. One execution authority owns admission, dispatch and settlement for that attempt. The guest protocol and [Python](https://github.com/nshkrdotcom/snakepit/tree/main/python) and [Rust](https://github.com/nshkrdotcom/snakepit/tree/main/native) SDKs carry requests, typed values, raw bytes and terminal responses. Language-specific handlers live in SnakeBridge.

The default [Direct path](guides/direct.md) gives each client one serial endpoint, one Sub session with a Port, one native guardian and one guest. The endpoint rejects contention before it can build a queue. Sub keeps control and cleanup available while a call is blocked. Full with pooling disabled uses the same path.

| Outcome | What the caller can conclude |
|---|---|
| `:rejected` | The attempt did not dispatch. A busy lane is one possible reason. |
| `:completed` | A matching terminal response arrived. Check for a foreign error before using the value. |
| `:unknown` | Dispatch may have occurred. Repeating the operation could repeat an effect. |

An outcome alone cannot prove process cleanup. Linked clients depend on their original VM. With **Independent custody**, Managed records the exact launch intent before process creation. A new controller can inspect and reclaim the original domain after loss. Recovery does not replay a call or revive a handle. An authenticated native agent can host the guest remotely while the controller keeps execution authority.

## Scope and roadmap

The [integration consumer](https://github.com/nshkrdotcom/snakebridge/tree/main/integration/contracts) exercises generated Python and typed Rust calls on native Windows and WSL Linux. Development checks cover linked and local Independent execution, remote custody in both directions, multiple clients, bounded I/O, controller loss and confirmed process-group or Windows Job cleanup.

The [architecture](guides/architecture.md) separates capabilities so an application starts only the services it selects.

| Component | Responsibility |
|---|---|
| Core and Worker | Define request and outcome contracts, enforce admission and own the live execution state. |
| Direct and the Sub adapter | Bind a client to one endpoint and its selected process custody. |
| Managed, Pool and Full | Compose lifecycle management, capacity, selection and host supervision. |
| Future gRPC and Jobs extensions | Separate development projects, excluded from the active workspace. |

The next goal is to extend the verified Direct behavior to pooled execution and remote execution authorities. Additional transports and durable jobs need separate evidence for authorization, overload, interruption and recovery. Remote native custody already works with the authority on the controller. Moving that authority is a separate design problem.

See [execution boundaries](guides/execution_boundaries.md), [verification](guides/verification.md) and the [shared architecture](https://github.com/nshkrdotcom/docs/tree/main/snake-v2-architecture) for the guarantees and remaining work.

## License

MIT License - see [LICENSE](https://github.com/nshkrdotcom/snakepit/blob/main/LICENSE) for details.

## Building local Hex archives

Run `mix hex.build` inside an active library project with no MIX_ENV override. Projects with workspace dependencies select the package environment for Hex builds. Use `MIX_ENV=package` explicitly in automated builds. Ordinary workspace development continues to use the checked-out sources. Inspect the archive requirements before release. Building an archive neither publishes it nor installs native programs.

A generated client needs only `snakebridge_runtime`, which pulls in `snakepit_core`. The host application can add `snakebridge` and its chosen execution provider. Each Sub adapter also needs the corresponding Sub packages and a qualified native installation. Keep observer tools, Python environments and Rust builds on the author side. Use a private registry with the coordinated archives for installation checks. Earlier public versions are not a substitute for this development set.
