# Verification and implementation status

## Status of this deliverable

The source defines actual Core types and validators, effect behaviours, deterministic attempt and pool models, endpoint/pool coordinators, explicit supervision, lifecycle custody, a concrete Systemd provider and the gRPC client/session/codec. These are reviewable executable specifications, not success-returning placeholders. Deterministic bindings/providers appear only in tests.

**Native compilation has not been verified.** Erlang, Elixir and Mix are absent from the authoring environment. Native commands were attempted and could not execute. Consequently there is no claim that formatting, warnings-as-errors, ExUnit, ExDoc, real Weld, live Elixir/gRPC, or a detached consumer passed. The ZIP is the source skeleton, not a prequalified Weld output.

## Meaningful gates

| Gate | What it establishes | Observed status |
|---|---|---|
| Core tests | Tagged values, scope/handle fences, identity and attempt settlement | Written; native execution unavailable. |
| Worker tests | Direct admission, original-owner monitors, uncertainty, resource cleanup, owned startup/shutdown and provider evidence | Written; native execution unavailable. |
| Pool tests | Bounded physical queue, eligible-member admission, original caller propagation and settled forwarded-owner loss | Written; native execution unavailable. |
| Composition tests | Explicit direct/pool paths, isolated startup failure, retained recovery stores, unique intent identities and optional placement | Written; native execution unavailable. |
| gRPC tests | Configuration, bounded neutral envelopes and session/client contracts | Written; native execution unavailable. |
| Bridge Python tests | Guest semantics, wire/lease model and observer behavior | 28 passed; these do not execute the Elixir client. |
| Actual public-caller integration | Generated/dynamic call through BEAM endpoint/pool and real Python gRPC | Delivered in Bridge; unrun. |
| Remote TLS / owned host | Independent network deployment and actual contained workload reclamation | Explicit profiles delivered; unrun. |
| Real Weld / detached consumers | Source closure, flat application identity, assets and two-product coexistence | Scripts and fixtures delivered; unrun. |

The supplied full Python qualification script reports two live-gRPC skips and then exits **2 / blocked** because grpcio/protobuf and the BEAM tools are absent. It does not turn those skips into a successful composed-path result.

## Entry points

`scripts/check.sh` runs actual source boundary checks, dependency resolution, Blitz compilation/tests, documentation and formatting. `scripts/verify_weld.sh` invokes real Weld projection/verification. Bridge's `scripts/check_schema.sh`, `check_runtime.sh`, `check_consumer.sh` and `check_hex_consumer.sh` cover different composed forms. The exact commands and prerequisites are in [build and release](build_and_release.md).

Static inspection confirms the intended dependency direction and absence of Python guest files in Pit. Shell syntax and Python syntax were checked separately. These are useful structural evidence; they cannot discover all Elixir syntax/type/API errors or replace compilation.

## Deliberate capability limits

The initial contract has one serial endpoint, unary invocation, explicit resources and pull cursors. No production implementation is claimed for multi-BEAM routing, durable jobs, automatic replay/failover, callbacks, push streaming, same-incarnation resume, zero-copy transfer, in-process execution or tracing exporters. Their absence is reflected in capabilities and explicit rejection paths. The initial remote Python path itself is implemented, but has not been exercised with BEAM in this environment.

Systemd is a concrete optional provider with explicit platform/authority prerequisites. A live host crash, surviving descendant, delayed manager action and cold-recovery experiment are required to qualify its physical guarantees. Deterministic evidence tests alone do not establish those guarantees. External stores must be exclusively owned; no distributed lease is implied.

The shared `architecture/validation.md` retains the cross-repository evidence classification and audit review results. It is not a checklist of architecture left for another agent to invent.
