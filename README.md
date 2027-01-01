# Snakepit foundation candidate

**Release status:** this is an unreleased, incomplete foundation source candidate. Version `2.0.0` identifies the coordinated source format; it does not assert publication, source closure or qualification.

Snakepit separates execution authority, guest conversation and process custody. A host selects a reviewed operation and an authenticated principal. One serial authority admits an attempt, dispatches it once and reports the evidence available at its original deadline. SnakeBridge supplies language binding semantics; Sub supplies optional process custody. An independently operated PG3 service needs neither Sub acquisition nor a right to stop its process.

The foundation revision changes all participating repositories together. Keep the coordinated `snakepit`, `snakebridge` and `sub` replacement sources as siblings for development. Do not combine this tree with earlier package APIs or a historical Sub checkout.

## Current source boundaries

| Package | Responsibility |
| --- | --- |
| `snakepit_core` | Pure request, operation, value, identity, admission, resource and settlement contracts; invoke-only executors remain valid. |
| `snakepit` | Distinct owned Guest and attached Endpoint shells, bounded inlets, PG3 codec, carriers and conversation binding. |
| `snakepit_pool` | Bounded selection and checkout; observations never replace final authority. |
| `snakepit_runtime` | Explicit lifecycle and host composition; cleanup-only successor recovery. |
| `snakepit_sub` | Local/Remote Direct custody adapter and copied one-shot CLI backend. |
| `snakepit_sub_ind` | Independent custody adapter and durable original-intent ownership. |

Python and Rust SDKs use semantic guest protocol 4 over the existing PG3 codec. A static Descriptor is validated before `factory(SessionContext)` can construct foreign state. Each supported process can enter serving once. Fixed grants, managed renewal and native custody horizons are separate.

`rejected` means positive nondispatch evidence. `completed` records a correlated terminal and may contain a foreign error. `unknown` preserves effect uncertainty. Cleanup and result validity are independent facts. Timeout, task cancellation, replacement and an acknowledged stop do not prove cessation or rollback.

## Development and verification

Read [contract development](guides/contract_development.md), [configuration](guides/configuration.md) and [verification](guides/verification.md). The selected toolchains are Elixir 1.20.5, OTP 29.1.2, Rust 1.98.0 and Python 3.13 or later. Native targets are Linux GNU and Windows MSVC, each on x86_64 and aarch64. A build or a run on one coordinate supplies no evidence for another.

The source contains real Python SDK tests, an existing neutral direct consumer, cross-language codec tooling, installed external-service fixtures, a protected-native renewal producer and a finite package coordinator. Prepared Endpoint Sessions retain original acquisition through owner death; target-native TLS/local fixtures cover explicit authentication, frame, cancellation and sibling histories. Remaining ordinary work includes complete equivalent Guest/Endpoint/neutral histories, all selected Sub provider and native failure joins, whole-path saturation and the remaining inherited-test guarantee audit. Those gaps must be corrected before a release or a final local qualification session. An absent native fixture is an explicit failure, never a positive capability.

The current engineering delivery preserves executed Python evidence separately from uncompiled BEAM/Rust source and unexecuted native target gates. The living engineering set supplied with the coordinated source archives is the design of record. It is not a runtime dependency.

## Packaging

All six Hex packages and both public neutral Cargo crates use candidate version `2.0.0`; Sub dependencies use `0.2.0`. Package creation alone is not package verification. Run the [prepublication coordinator](integration/contracts/qualification/packages/README.md) against exact artifact inputs. It verifies detached Cargo, Hex and Python consumers without requiring unpublished SDK registry availability, a temporary registry or live sibling source. Do not publish or push based on historical permissions.

See the [MIT license](https://github.com/nshkrdotcom/snakepit/blob/main/LICENSE).
