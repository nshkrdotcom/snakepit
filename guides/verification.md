# Skeleton verification and evidence

The delivered source trees establish the selected component boundaries and initial contract mechanisms. They are not production-release artifacts. The original RFC source was revised; Git history and generated build caches are not in the source ZIPs.

## Original RFC verification snapshot

| Check | Result |
|---|---|
| Python semantic guest | 18 passed, including awaitable refusal, strict/ref/materialization, cursor value/frame failures and constrained service authorization |
| Python wire, lease and live TCP gRPC | 11 passed, including two live TCP cases |
| Python observer | 7 passed, including native method descriptor binding |
| Python suite total | **36 passed, no skips** |
| Publication staging and independent Python guest assembly | Explicit source staging/assembly checked; no actual Weld build or wheel/sdist build claim |
| Shell syntax, ZIP integrity and source inspection | Checked separately |

Python 3.13.5, grpcio 1.80.0 and protobuf 6.33.6 were available; the latter two differ from the authored candidate pins. These tests do not exercise the Elixir client. Erlang, Elixir and Mix were absent; attempted installation was blocked by network/DNS. Native compilation, formatting, ExUnit, ExDoc, actual Weld, generated BEAM, schema regeneration, live Elixir/gRPC, remote TLS, real Systemd reclamation and detached consumer checks remain unrun. This is a verification limitation, not an additional architectural requirement. The source contracts and tests are included for local execution.

## Commands

Run `scripts/check.sh` for native source checks and the relevant repository's `scripts/verify_weld.sh` for projection. Bridge provides `scripts/check_python.sh`, `scripts/check_runtime.sh`, `scripts/check_schema.sh`, and detached consumer commands. See [build and release](build_and_release.md) for exact profiles and prerequisites. No missing tool is reported as a successful gate.

## Scope

The implementation-phase plan contains feature migration, additional ergonomics and conditional profiles. In particular, no initial profile promises streaming push, callbacks, concurrent/free-threaded execution, embedded runtimes, zero-copy or distributed BEAM ownership. No best-effort process group is an owned lifecycle provider. Portable execution uses attachment.

The local durable-job prototype was exercised separately with BEAM and guest termination, result-write failure, and restart from a persistent VM disk. These observations inform the storage decision.

## Foundation revision status

The [D-17–D-26 refinement](foundations.md) is architecture and skeleton work only. No builds, tests, native toolchains, real transport, recovery or consumer qualification were run. The new profile/recipe/transfer shapes are not implemented capabilities. Generated Python export-table deployment and referenced receiver calls are blocked; contract-bound durable work is refused. Future gates require actual evidence; no positive claim is inferred from static checks.
