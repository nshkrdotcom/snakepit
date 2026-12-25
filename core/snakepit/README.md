# Snakepit Worker

The generated development consumer uses `Snakepit.Worker.Guest` for linked and
Independent custody. Its deterministic `Guest.State` reducer owns admission,
publication, deadlines and settlement. The GenServer commits one transition or
effect per callback; it holds the actual custody adapter, port, aliases, monitors
and timers. The [custody port](../../guides/custody_port.md) defines the adapter
contract. The service endpoint below is a separate composition.

The terminal transition validates correlation and assesses the result with the
installed definition at the instant the receipt is observed. Assessment is a
bounded pure decision in that transition. A later deadline, caller death or
custody loss cannot discard a known receipt while waiting for another callback.
A copied terminal receipt remains completed if a later read acknowledgment
fails. An invalid result remains completed with invalidity and quarantine. A
resource result remains staged until the original caller confirms it.
The terminal receipt and caller-return signal are separate.
A healthy serial call returns after its admission cell is released, including
required acknowledgment and renewal. A later custody failure or the original
caller deadline cannot replace a known receipt. A competing call can still be
rejected as busy; there is no additional direct-call queue.
Caller death during lease refresh removes that caller while maintenance retains
the lane. Native renewal uses its original send instant, and a later observation
or guest reply cannot extend that instant. Cleanup failure retains uncertainty;
endpoint death does not certify physical retirement. For local IPC, the guest
keeps the channel open after its close reply. The controller validates that
reply and closes the carrier before awaiting native exit; an unexpected channel
loss before the reply still requires custody cleanup.

An independently supervised endpoint depends only on Core. It can be called
directly or selected by an application's own orchestrator or an optional pool.
No pool starts implicitly.

```elixir
{:ok, endpoint} = Snakepit.Worker.Endpoint.start_link(
  authority_id: "application", id: "worker-a",
  binding: MyBinding, binding_options: connection_options, catalog: catalog, admission_policy: policy,
  ownership: :attached
)

outcome = Snakepit.Worker.Endpoint.invoke(endpoint, request)
```

The endpoint accepts a `Snakepit.Core.Binding` and runs one request at a time in
supervised tasks. A busy direct endpoint rejects; it has no hidden scheduling
queue. It monitors the original caller, runs a deadline timer, checks nested
handles before dispatch, and quarantines after possible execution with no known
result. Killing an Elixir task or closing a channel does not prove guest code
stopped. Late replies cannot reopen the endpoint or replace a returned outcome.

An executor forwarding through tasks passes `caller: original_pid` separately
from the portable Request. Scope records associate that local monitor with an
opaque owner ID. Passing a handle does not transfer ownership. Owner loss
revokes its scopes and runs serial guest cleanup; failed cleanup quarantines.
Pool selection metadata adds no resource authority, and a pool restart does not
invalidate scopes whose owner, endpoint and incarnation remain alive.

`open_scope/3`, `close_scope/3` and `release/4` use the same binding with operation
namespace `snakepit.resource`. A failed scope open can have an unknown outcome;
the API reports `scope_open_unknown` and never publishes an unconfirmed scope.

Reconnect is explicit and never replays a request. Following uncertainty, a
connection reporting the same incarnation remains quarantined because a socket
alone cannot prove quiescence. A replacement incarnation establishes a new epoch.
Previously issued handles remain stale.

Bindings advertise snakepit.capabilities/1 and a map of allowed operation namespaces. Missing permission fails closed. For recoverable ownership see [ownership](../../guides/ownership.md).
