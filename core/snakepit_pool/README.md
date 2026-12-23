# Snakepit Pool

Use a pool when the host needs selection or queueing. A [pinned client](../../guides/direct.md) needs neither. This package depends only on snakepit_core.

For local serial guests, pass a list of ready member descriptors as `members:`. For an attached executor, pass `workers:` and `executor:`. Configure `max_active`, `max_queue` and an optional selection policy per instance. The default is round robin among eligible workers. A scope keeps its original endpoint affinity.

The coordinator charges bounded checkout metadata, selects members, observes callers and enforces deadlines. The caller keeps its payload and submits directly. A fixed local member grants one reservation on the same gate used by pinned callers and other pools. The endpoint checks the request and owns resource publication. Losing the caller or scheduler cannot certify guest cessation. There is no automatic replay after possible dispatch.

Run `mix test` here for the model and coordinator. See [execution](../../guides/execution.md), [ownership](../../guides/ownership.md) and the [live consumer](../../guides/contract_development.md) for end-to-end checks.
