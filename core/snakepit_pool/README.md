# Snakepit Pool

Use a pool when the host needs selection or queueing. A [pinned client](../../guides/direct.md) needs neither. This package depends only on snakepit_core.

For local serial guests, pass a list of ready member descriptors as `members:`. For an attached executor, pass `workers:` and `executor:`. Configure `max_active`, `max_queue` and an optional selection policy per instance. The default is round robin among eligible workers. A scope keeps its original endpoint affinity.

The coordinator charges bounded checkout metadata, selects members, observes callers and enforces deadlines. The caller keeps its payload and submits directly. A fixed local member grants one reservation on the same gate used by pinned callers and other pools. The endpoint checks the request and owns resource publication. Losing the caller or scheduler cannot certify guest cessation. There is no automatic replay after possible dispatch.

Run `mix test` here for the model and coordinator. See [execution](../../guides/execution.md), [ownership](../../guides/ownership.md) and the [live consumer](../../guides/contract_development.md) for end-to-end checks.


Fixed descriptors returned by `Snakepit.Direct.member/1` include exact
`bindings: %{operation_reference => binding_id}` evidence. Members sharing a
catalog ID must supply identical binding evidence; equal reference membership
alone is insufficient. Identical catalog replicas are allowed.

An occupied endpoint gate is temporary contention. The Pool tries each eligible
member once, then retains the original bounded queue entry and deadline. A
single retry timer provides progress when pinned clients or another Pool release
the gate. A missing gate or dead endpoint permanently excludes that member.
New and queued scopes pinned to an excluded member fail promptly; they never
migrate to a replacement.

After a grant, timeout or endpoint death retains exact unresolved debt with the
ticket, member, target, request key, deadline and observed cause. Only the matching
endpoint disposition clears it. `status/1` reports unresolved debt separately
from active and queued calls. No caller timeout replays a possibly accepted call.
