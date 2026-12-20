<div align="center">
  <img src="assets/snakepit.png" alt="Snakepit Logo" width="225">
</div>

# Snakepit

[Execution boundaries and ownership](guides/execution_boundaries.md) · RFC 002 design constraints

Start with [Snakepit Lite](guides/direct.md). The Full root retains registry routing, pools, recoverable custody and durable jobs.
Start with the [contract consumer and onboarding guide](guides/contract_development.md).

[![Hex Version](https://img.shields.io/hexpm/v/snakepit.svg)](https://hex.pm/packages/snakepit)
[![Hex Docs](https://img.shields.io/badge/hex-docs-lightgreen.svg)](https://hexdocs.pm/snakepit)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](https://opensource.org/licenses/MIT)
[![Elixir](https://img.shields.io/badge/Elixir-1.18%2B-purple.svg)](https://elixir-lang.org)

Snakepit executes portable operations in Elixir. Supply an invoke-only backend, attach a service, manage workers or select a pool. The initial communication binding is gRPC and supports local and networked guests. Python's calling conventions and guest implementation live in SnakeBridge.

This repository is an architectural skeleton. It contains real types, reducers, endpoint/pool orchestration, gRPC code, and executable contract tests. It is not a claim of production qualification. See [verification](guides/verification.md) for the exact implementation and execution status.

## Single-host durable jobs (prototype)

SQLite and direct guest writes are under architecture review. The release requirement is durable acceptance and recovery without silent replay.

`Snakepit.Jobs.open/1` selects a private directory on persistent storage. Use `Snakepit.submit/5` with a stable submission key, a host-approved workload release ID, a copied-value operation and a finite budget. If the acceptance reply is lost, recover the retained ID with `Snakepit.Jobs.lookup(store, submission_key)`. Save the returned ID for `Snakepit.status/2`, `Snakepit.result/2` and `Snakepit.cancel/2`. The serial worker commits its own result while the submitting application is offline. Seven-day-old terminal rows become eligible for explicit pruning. SnakeBridge provides the shipped Python worker and its launch instructions.

See [direct execution](guides/direct.md) for the pool-free executor and optional Sub source extension.

## Lite and Full source compositions

| Project | Source dependencies | Role |
|---|---|---|
| `core/snakepit_core` | None | Pure execution contracts, values, identities, attempt transitions |
| `core/snakepit_worker` | Core | Serial endpoints and direct execution |
| `extensions/snakepit_grpc` | Core; gRPC libraries | Authenticated transport and leased session protocol |
| `core/snakepit_pool` | Core | Optional bounded admission, selection, and scope routing |
| `core/snakepit_lite` | Core, optional Worker | Direct executors and pinned endpoints |
| `core/snakepit_managed` | Core + Worker | Recoverable lifecycle and systemd |
| `extensions/snakepit_sub` | Worker + Sub | Optional local custody |
| `core/snakepit` | Core, Worker, Managed, Pool, gRPC, Telemetry, SQLite | Explicit supervision, local authority resolution and instrumentation |

The root `mix.exs` contains Blitz, Weld, and documentation tooling only. Native projects have independent compile and test entry points. Weld aggregates the internal closure rooted at `core/snakepit` into the existing `snakepit` artifact. No component requires a new Hex package.

## Public shape

The host chooses the gRPC driver's bounded receive policy in its own config:

```elixir
import Config
config :grpc, max_message_length: 8_388_603
```

Define the [host admission policy](guides/direct.md) over the approved deployment and current request. The host then starts its chosen topology.

```elixir
children = [
  {Snakepit.Runtime,
   authority_id: "analysis",
   workers: [
     [id: "python-a", binding: Snakepit.GRPC.Binding, catalog: catalog, admission_policy: policy,
      binding_options: [endpoint: "python-a.example:7443", worker_id: "python-a",
                        token_file: "/run/secrets/worker-token",
                        tls: [cacertfile: "/etc/worker-ca.pem"]]]
   ],
   pools: []}
]

target = Snakepit.worker("python-a", authority_id: "analysis")
```

This is a **direct attached network worker**; no pool is started. Add more worker entries to manage several explicit endpoints. Add a pool with `workers: ["python-a", ...]` only when admission and selection are needed. The same Core request can target `Snakepit.pool("batch", authority_id: "analysis")`.

Use SnakeBridge's runtime or generated bindings for Python operations. Snakepit's operation envelope is language-neutral. For local testing, gRPC has an explicitly named loopback-only insecure mode; network configuration requires authenticated TLS.

`node: :local` is the initial default for the **Elixir execution authority**, not the Python host. The same target data can be handled by a future placement-aware executor; this composition rejects other placement selectors before dispatch. It does not start BEAM distribution implicitly.

## Build and inspect

Put the repositories beside each other as `snakepit/` and `snakebridge/` for native development. From this root:

```sh
mix setup
mix ci
mix docs
```

`mix docs` fetches the composition project's dependencies before invoking ExDoc. Use `scripts/check.sh` for native gates and `scripts/verify_weld.sh` for the real projection/qualification commands. Read [composition and packaging](guides/composition_and_packaging.md) before interpreting those results; consumer verification of unpublished products needs the actual candidate artifacts.

## Guides

- [Explicit configuration](guides/configuration.md)

- [Architecture and source closures](guides/architecture.md)
- [Direct, pooled, and custom execution](guides/execution.md)
- [Supervision, ownership, and reclamation](guides/ownership.md)
- [gRPC deployment](guides/grpc.md) and [exact channel contract](guides/grpc_protocol.md)
- [Optional node, budgets, and trace identity](guides/distribution_and_tracing.md)
- [Composition, Blitz, and Weld](guides/composition_and_packaging.md)
- [Build and release commands](guides/build_and_release.md)
- [Verification and implementation status](guides/verification.md)

The [shared Snakepit & SnakeBridge architecture specification](https://github.com/nshkrdotcom/docs/tree/main/snake-v2-architecture) contains the cross-repository architecture, diagrams, decisions, requirements, and implementation-phase plan.

## License

MIT License - see [LICENSE](LICENSE) for details.

## Foundation refinement

See [D-17–D-26 skeleton boundaries](guides/foundations.md) for the coordinated architecture revision and explicit deferred profile boundaries. This revision is not a release or runtime qualification.
