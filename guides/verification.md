# Skeleton verification and evidence

The delivered source trees establish the selected component boundaries and initial contract mechanisms. They are not production-release artifacts. The original RFC source was revised; Git history and generated build caches are not in the source ZIPs.

## Original RFC verification snapshot

| Check | Result |
|---|---|
| Python semantic guest | 18 passed, including awaitable refusal, strict/ref/materialization, cursor value/frame failures and constrained service authorization |
| Python wire, lease and live TCP gRPC | 11 passed, including two live TCP cases |
| Python observer | 7 passed, including native method descriptor binding |
| Python suite total | **36 passed, no skips** |

| Shell syntax, ZIP integrity and source inspection | Checked separately |



## Commands



## Scope

The implementation-phase plan contains feature migration, additional ergonomics and conditional profiles. In particular, no initial profile promises streaming push, callbacks, concurrent/free-threaded execution, embedded runtimes, zero-copy or distributed BEAM ownership. No best-effort process group is an owned lifecycle provider. Portable execution uses attachment.

The local durable-job prototype was exercised separately with BEAM and guest termination, result-write failure, and restart from a persistent VM disk. These observations inform the storage decision.

## Foundation revision status

The [D-17–D-26 refinement](foundations.md) is architecture and skeleton work only. No builds, tests, native toolchains, real transport, recovery or consumer qualification were run. The new profile/recipe/transfer shapes are not implemented capabilities. Generated Python export-table deployment and referenced receiver calls are blocked; contract-bound durable work is refused. Future gates require actual evidence; no positive claim is inferred from static checks.
