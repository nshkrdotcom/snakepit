<p align="center">
  <img src="assets/snakepit-logo.svg" width="200" height="200" alt="Snakepit" />
</p>
<p align="center">
  <a href="https://github.com/nshkrdotcom/snakepit"><img src="https://img.shields.io/badge/GitHub-snakepit-30363d?logo=github" alt="GitHub repository" /></a>
  <a href="https://hex.pm/packages/snakepit"><img src="https://img.shields.io/hexpm/v/snakepit.svg" alt="Hex.pm" /></a>
  <a href="https://hexdocs.pm/snakepit"><img src="https://img.shields.io/badge/docs-hexdocs-blue.svg" alt="HexDocs" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-64748b" alt="MIT License" /></a>
</p>

# Snakepit

Snakepit runs calls from Elixir against persistent guests. It decides whether a call may start, checks the reply and records what the caller can safely conclude if the connection disappears.

Use [SnakeBridge](https://github.com/nshkrdotcom/snakebridge) to generate Python and Rust bindings. Use [Sub](https://github.com/nshkrdotcom/sub) when your application should own the native process. You can also attach to an existing guest service without acquiring permission to stop it.

> **Unreleased source.** Use sibling checkouts of Snakepit `2.0.0`, SnakeBridge `2.0.0` and Sub `0.2.0` for development. The Hex and HexDocs badges refer to the earlier published API. See [development evidence](#development-evidence-through-january-1-2027) for the scope of the checks.

Start with [Direct execution](guides/direct.md) to choose who launches the guest and how calls reach it. See [invocation and settlement](guides/execution.md) for handling lost replies and scoped resources.

## Architectural separation

```text
  ELIXIR CALLER / SNAKEBRIDGE GENERATED API
                     |
                     |  Operation ID + interface hash + monotonic deadline
                     v
  +-------------------------------------------------------------------+
  | SNAKEPIT AUTHORITY (Worker.Guest or Worker.Endpoint)              |
  |   Applies snakepit_core rules to caller, deadline, value limits,  |
  |   operation identity and live handles before dispatch.            |
  +------------------+-----------------------------------+------------+
                     |                                   |
       PG3 v3 frames | (protocol 4)         optional     | custody port
       (:stdio, IPC, |  or mTLS 1.3)        lifecycle    | (`snakepit_sub*`)
                     v                                   v
  +----------------------------------+     +--------------------------+
  | PERSISTENT GUEST OR SDK SERVICE  |     | SUB GUARDIAN (OPTIONAL)  |
  |   Python (`snakepit_guest`)      |<----+   `subd` / `subd_ind`    |
  |   Rust (`snakepit-guest`)        |     |   Linux group / Win Job  |
  +----------------------------------+     +--------------------------+
```

1. **Owned `Worker.Guest` vs attached `Worker.Endpoint`:** When Snakepit starts a worker through `snakepit_sub` or `snakepit_sub_ind`, `Worker.Guest` pairs one acquired native custody identity with one PG3 conversation. When connecting to an already-running external Python or Rust service over mutual TLS, `Worker.Endpoint` and `Binding.Guest.Session` enforce the exact same admission and resource laws without acquiring Sub custody or claiming permission to kill the remote process.
2. **Pure core (`snakepit_core`).** Requests, values, identities and settlement rules live in a dependency-free package. The OTP workers supply time, caller liveness, carrier events and custody receipts.
3. **Bounded carriers.** The same PG3 codec (version 3, guest protocol 4) runs over managed stdio, a local socket or named pipe, or mutual TLS 1.3. The initial handshake allows 32,768 bytes. Later frames use negotiated limits. A carrier failure never silently changes the transport.

## What the caller knows

When a reply disappears after a database write, retrying can repeat the write. Snakepit reports the execution outcome separately from result validity and resource safety.

| Outcome | What occurred | Caller and resource rule |
| --- | --- | --- |
| `:rejected` | Positive nondispatch evidence: refused locally before write (`:busy`, invalid options, `:stale_handle`) or explicitly refused (`Refused`) by the guest SDK before entering effectful foreign code. | Zero effectful foreign code executed on this attempt. Existing scopes keep their independent lifetimes. |
| `:completed` | The guest reported completion, possibly with a structured `foreign_error`. | Inspect the error and result validity. A valid copied value can survive a failed finalizer even when the endpoint is quarantined. |
| `:unknown` | Dispatch may have occurred (delivery itself may be uncertain, or the connection dropped/expired before a terminal reply arrived). | The foreign call may have mutated external state. Automatic replay is forbidden, and the affected domain is fenced. |

**Result validity and physical cleanup are separate facts.** A caller timeout, task cancellation, worker replacement, or stop acknowledgment never proves that a foreign thread ceased executing or rolled back an external write. Endpoint retains its active domain plus at most one unresolved prior domain, refusing a third until `Snakepit.Worker.Endpoint.reconcile_cleanup/3` verifies sufficient original cleanup evidence.

## Package and SDK layout

| Component | Path | Responsibility |
| --- | --- | --- |
| `snakepit_core` | `core/snakepit_core` | Pure request, operation, value, fence, admission, scoped-handle, and settlement contracts. Invoke-only consumers need nothing heavier. |
| `snakepit` | `core/snakepit` | Owned `Worker.Guest` and attached `Worker.Endpoint` shells, bounded inlets, PG3 v3 codec, and `:stdio` / `:local` / TLS 1.3 carriers. |
| `snakepit_pool` | `core/snakepit_pool` | Bounded member checkout and scheduling metadata; final dispatch authority always re-verifies at the worker. |
| `snakepit_runtime` | `core/snakepit_runtime` | Supervised host composition, prepared endpoint continuity across tree restarts, and cleanup-only successor recovery. |
| `snakepit_sub` | `extensions/snakepit_sub` | Local and Remote Direct custody adapter over Sub (`Sub`, `SubRemote`) plus the stateless one-shot `Snakepit.Sub.CLI` backend. |
| `snakepit_sub_ind` | `extensions/snakepit_sub_ind` | Local and Remote Independent custody adapter (`SubInd.Local`, `SubIndRemote`) with durable launch-intent ownership. |
| Python Guest SDK | `python/src/snakepit_guest` | Semantic protocol 4 guest driver for Python 3.13+; validates static `Descriptor` before `factory(SessionContext)` and enters serving at most once. |
| Rust Guest SDK | `native/crates/guest` | Compiled Rust PG3 protocol 4 guest runtime with bounded pre-allocation and zero-Sub neutral serving support. |

## Carriers, hybrid diagnostics, and streaming boundaries

Each guest client currently executes one serial request-response lane (`:busy` on concurrent contention; run multiple clients or `snakepit_pool` for parallel progress):

- **Transport vs application streaming:** Sub already streams raw process pipes with bounded credit, and Snakepit's carriers move length-prefixed PG3 frames incrementally under strict memory caps. At the application protocol layer (protocol 4), calls are unary request-response turns; incremental token/progress frames within a single invocation and bidirectional application streams are explicit future protocol extensions rather than hidden polling loops.
- **Hybrid and custody-only carriers:** Direct local IPC and mutual TLS 1.3 run under either `Custody-only` (zero guardian stream threads) or `Hybrid` interaction. In `Hybrid` mode, PG3 traffic bypasses the Sub guardian while Snakepit's Sub adapters capture both outputs and internally drain `stderr` (exposing a general-purpose application consumer for hybrid diagnostics remains open work).

## Development evidence (through January 1, 2027)

The [qualification record](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/qualification.md) identifies the source revisions for each check. The matrix covered x86-64 Linux under WSL and development-signed Windows. Detached release qualification remains separate.

| Verification area | Recorded evidence |
| --- | --- |
| PG3 binary codec & 3-way fuzzing | The earlier codec review at `7f59543` compared 1,728 cases across Elixir, Python and Rust. Both hosts used matching input hashes. The Python check rejected an adversarial 7 MiB frame with under 64 KiB peak measured allocation. |
| 48-combination custody & carrier matrix | Python and Rust guests verified across `Direct`/`Independent` x `Local`/`Remote` x `Managed stdio`/`Custody-only mTLS`/`Hybrid mTLS + diagnostics` on x86-64 Linux and signed Windows, plus all 20 direct cross-host mTLS cases. |
| Lost reply & effect non-replay | Dropping the reply after a recorded external marker returned `:unknown`; replacement recovery completed a new call while leaving exactly one marker on disk. |
| External mTLS services (no Sub) | Standalone Python and Rust SDK services refused malformed spans while keeping sessions usable, preserved copied results on finalizer failure while quarantining the endpoint, and completed external retirement. |

## Toolchains, verification, and detached packaging

Pinned development toolchains: **Elixir 1.20.5**, **OTP 29.1.2**, **Rust 1.98.0**, and **Python 3.13+** across x86-64 Linux (GNU) and Windows (MSVC). A passing run on one host target never substitutes for execution on another.

```sh
# Workspace compilation, boundary checks, and routine async suites
mix ci

# Frame vector parity check between workspace and Python guest package
cd integration/contracts
mix snakepit.frames --check

# Real Python 3.13 interpreter TLS and external service retirement suites
mix test --include slow test/python_tls_test.exs
mix test fixtures/foundation/tests/service_owner_test.exs --warnings-as-errors
```

All six Hex packages and both public neutral Cargo crates use candidate version `2.0.0` (pairing with Sub `0.2.0`). Before any release, run the [artifact-only prepublication coordinator](integration/contracts/qualification/packages/README.md) to verify detached Cargo, Hex, and Python consumers without live sibling source paths or temporary registries.

## Guides

- [Architecture and dependency boundaries](guides/architecture.md)
- [Direct execution and carrier selection](guides/direct.md)
- [Invocation, scoped resources, and settlement](guides/execution.md)
- [Effect boundaries and authority](guides/execution_boundaries.md)
- [Execution foundation contracts (PG3 v3 / protocol 4)](guides/foundations.md)
- [Ownership, debt, and explicit old-domain reclamation](guides/ownership.md)
- [Custody port adapter contract](guides/custody_port.md)
- [Identity, locality, monotonic deadlines, and tracing](guides/distribution_and_tracing.md)
- [Configuration](guides/configuration.md)
- [Contract development](guides/contract_development.md)
- [Composition and packaging](guides/composition_and_packaging.md)
- [Builds, artifacts, and release status](guides/build_and_release.md)
- [Qualification and verification](guides/verification.md)

## License

Copyright © 2025 NSHkr. Released under the [MIT License](LICENSE).
