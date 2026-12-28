# Direct acceptance consumer

Before work and on resumption, refresh the [whole-system working method](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/working-method.md). Trace affected ownership and failure paths. Simplify at the responsible layer, preserve guarantees and remove obsolete paths. Consolidate evidence in existing consumer scenarios and qualify coherent changes together.

The [release contract](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/20261219/acceptance.md) defines the gate. The reference consumer in integration/contracts imports Worker and its neutral contracts. No guest language, external database, service manager, signing setup, global registry or Sub checkout is needed here. Bridge owns the live gate. Existing broad repository scripts are separate packaging and research tools.

Use native Linux or Windows with Elixir 1.18 or later and Hex. For Sub source builds, both the OTP runtime and the OTP version used to compile Elixir must be at least 28. The development pins align with Sub. Use the normal Elixir installer and `mix local.hex` if Hex is absent. macOS is deferred. All commands below work from the repository root in a shell or PowerShell.

    elixir --version
    cd integration/contracts
    mix deps.get --check-locked
    mix test --seed 41 --warnings-as-errors

Check the versions above before proceeding. Resolve the committed lock once, then reuse the checkout's dependencies for subsequent tests. Mix reports missing or divergent dependencies directly. No environment setup is needed. The only test dependency is StreamData 1.4.0.

Rerun with the printed seed and file:line. Use the existing consumer histories to isolate failures. Run the whole suite again with a fresh seed. Each case owns a separate journal. Doubles implement public Binding or Executor contracts. Include the deployment admission cases for an independently operated service. Deterministic gates establish concurrency, never timing guesses. These tests cannot certify containment, sockets or foreign language interoperability. Run the companion Bridge gate on both supported operating systems before a release.

## Direct boundary

P0 checks the actual request and exact approved operation pair. P1 shrinks
100 bounded histories against an independent effect journal. P2 varies
which client stalls, the number of contenders and equal payloads behind a
barrier. P3 injects a lost reply, peer crash, deadline or miscorrelated
reply after the effect. Keep faults deterministic so the dispatch boundary
is known. The companion Bridge consumer repeats the observable guarantees
over the [live matrix](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/initial-build.md)
with real generated calls. Keep the neutral suite free of guest dependencies.

P0 submits a bounded semantic invocation. The host selects the concrete route and
principal before granting the exact dispatch. A crossed principal, binding or
route must fail before any effect. P3 installs a typed authority definition and
observes quarantine after a bad completion without a caller validator. Structural
pool updates carry a catalog ID only. Direct raw and resource profiles retain
their own restrictions. No distributed runner is required for these contracts.

P4 in `integration/contracts/test/session_test.exs` specifies negotiated limits,
a stalled attachment, cancellation, sibling progress and stale epochs. The
reducer is exercised without a live multiplexed carrier. Live multiplexing requires separate evidence. The Full composition fixture
also requires an unaffected worker to remain callable on ambiguous custody.
See [foundation decisions](foundations.md).

## Linked custody on supported hosts

With locked dependencies and the native toolchain prepared, run
`mix test --warnings-as-errors --seed 41` from extensions/snakepit_sub and
repeat with seed 137. The adapter selects Sub and SubCore alongside Snakepit.
Its real fixture uses /usr/bin/sort on Linux and
SystemRoot/System32/sort.exe on native Windows. SubCore.Channel selects Linux
process-group containment or a private Windows Job, and the tests require
confirmed cleanup for that selected scope. Use the supported Sub source-build
and Windows signing configuration for the running host. This suite checks
transport and custody separately from the language consumers.

Call Sub.spawn_async from the endpoint and match the returned ticket before
passing the handle to Snakepit.Sub.Binding.bind/1. Keep the latest state from
submit/3 and receive_reply/2 in that same process. A status submission on a
suspect DOWN can establish stale attachment. Busy or expiry leaves ownership
unresolved. Retain the outstanding command tags on loss. Only one native
write may be pending. On acceptance or an ambiguous receipt submit
`{:await_write, id}` with the same ID. Advance only after matching the
offset, byte count and written state. Never resend the bytes. A receipt
alone cannot establish guest execution. Require final cleanup confirmation
for the selected containment before forgetting the handle. Linked starts use
a 512 KiB blocking capture limit and ten seconds of finalized-output retention.
The endpoint requests immediate forget after confirmed group cleanup.
Retention expiry never proves an unconfirmed domain safe.

## Future store

`snakepit_jobs` is outside the active workspace. Its SQLite dependency is
isolated from Full. For development of that standalone project only, run from
`extensions/snakepit_jobs`
`mix deps.get --check-locked` and `mix test --seed 41` to exercise the local
store. Reusing a submission key returns its original job ID only when the
release, budget and canonical copied operation are identical. Map construction
order does not change that identity; distinct values such as positive and
negative floating zero conflict. A conflict leaves the original record and
correlation unchanged. These cases do not qualify durable guest execution.

A reviewed invocation supplies a local map of up to 64 named arguments. Only
its lowered operation reaches the guest. A slots payload requires an operation
reference and strictly sorted unique name/value pairs. The SDK checks their
aggregate budget and borrow policy. A direct value cannot contain slots.
The wire codec checks contiguous offsets across the entire message. Rust
handlers use snakepit_wire::byte_slice for an individual value. The slice
borrows the frame and may be empty or start at a nonzero offset.
