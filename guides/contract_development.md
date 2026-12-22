# Direct acceptance consumer

The [release contract](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/20261219/acceptance.md) defines the gate. The reference consumer in integration/contracts imports Worker and its neutral contracts. No guest language, external database, service manager, signing setup, global registry or Sub checkout is needed here. Bridge owns the live gate. Existing broad repository scripts are separate packaging and research tools.

Use native Linux or Windows with OTP 29.1.2, Elixir 1.20.5 built for OTP 29 and Hex. Pins align with Sub. Use the normal Elixir installer and `mix local.hex` if Hex is absent. macOS is deferred. All commands below work from the repository root in a shell or PowerShell.

    elixir scripts/doctor.exs tools
    cd integration/contracts
    mix deps.get --check-locked
    cd ../..
    elixir scripts/doctor.exs
    cd integration/contracts
    mix test --seed 41

No packages were resolved during authorship. The first maintainer must explicitly run `mix deps.get` once in the new consumer, review and commit mix.lock, then use the locked command. Ready mode requires a nonempty lock and asks Mix to check the test dependency load paths without compiling. It fails closed on missing prerequisites. An unresolved lock is a blocker. No environment setup is needed. The only test dependency is StreamData 1.4.0.

Rerun with the printed seed and file:line. Preserve the smallest failing history as a consumer example. Run the whole suite again with a fresh seed. Each case owns a separate journal. Doubles implement public Binding or Executor contracts. Include the deployment admission cases for an independently operated service. Deterministic gates establish concurrency, never timing guesses. These tests cannot certify containment, sockets or foreign language interoperability. Run the companion Bridge gate on both supported operating systems before a release.

## Lite boundary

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
session reducer is deferred. This gate is open. The Full composition fixture
also requires an unaffected worker to remain callable on ambiguous custody.
See [foundation decisions](foundations.md).

## Linked custody on Linux

From extensions/snakepit_sub run `mix deps.get --check-locked` then
`CARGO_TARGET_DIR="$PWD/_build/native" mix test --seed 41`. The defining
project also resolves optional SubInd. Its tests require GNU wc at
/usr/bin/wc and exercise Linux group containment. This suite checks transport
and custody separately from the language consumers.

Call Sub.spawn_async from the endpoint and match the returned ticket before
passing the handle to Snakepit.Sub.Binding.bind/1. Keep the latest state from
submit/3 and receive_reply/2 in that same process. A status submission on a
suspect DOWN can establish stale attachment. Busy or expiry leaves ownership
unresolved. Retain the outstanding command tags on loss. A write receipt
alone cannot establish guest execution. Require final cleanup confirmation
for the selected containment before forgetting the handle.

## Optional store

Declare snakepit_jobs explicitly to use Snakepit.Jobs. Its SQLite dependency
is isolated from Full. From extensions/snakepit_jobs run
`mix deps.get --check-locked` and `mix test --seed 41` to exercise the local
store. These cases do not qualify durable guest execution.
