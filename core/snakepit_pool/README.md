# Snakepit Pool 2.0.0

**Release status:** this is an unreleased, incomplete foundation source candidate. Version `2.0.0` identifies the coordinated source format; it does not assert publication, source closure or qualification.

Explicit bounded scheduling over selected members. Eligibility is advisory; checkout reserves capacity for the original caller, which submits to final execution authority. Unknown dispatch never triggers transparent replay. Withdrawal, caller death and a replacement member do not erase original physical cleanup obligations.

See the repository guides for current source limitations, pinned toolchains and qualification commands. MIT; [LICENSE](LICENSE).

## Subscription ownership

Eligibility subscription and unsubscription callbacks execute in a finite owner
prepared by `Snakepit.Pool.prepare_options/1` in the stable host. Its exact lane
is retained in the child specification across Pool and runtime child-tree
restarts. There is one slot per configured target, including pending, active,
retiring and unresolved observation obligations. A deadline, callback result or
Pool death does not release a live callback. Actual callback DOWN and the
original state determine admission or retirement. Ambiguous callback failures
retain their slot; only explicit before-entry refusal can retry without an
acquired peer. Runtime unsubscription verifies the original peer PID before
calling it, so a replacement registry endpoint cannot discharge an old token.

`status/1` reports subscription capacity, callback workers, active and retained
slots, owner liveness and diagnostic-lane counters. A lost owner is not replaced.
Observation cleanup is distinct from native custody cleanup. The causal source
assertions are in `test/subscription_effects_test.exs`; they require the pinned
BEAM host and are not reported as executed in this source checkpoint.
