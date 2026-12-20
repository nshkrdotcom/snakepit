# Direct worker composition · RFC 002 amendment

Depend on core/snakepit_worker and the selected binding. Add extensions/snakepit_sub only for local Sub custody. It follows the sibling source layout and Sub's Elixir 1.20 floor. The full Weld root is unchanged.

After authenticating a peer, start Worker.Endpoint with the chosen binding. Given a local target and endpoint PID, use the returned options directly with Bridge.

    {:ok, opts} = Snakepit.Worker.Direct.pin(target, endpoint)
    {:ok, ctx} = SnakeBridge.Context.new(target, opts)

The PID pin is host-local. Fence intersection happens again at endpoint admission. Never serialize the route. Direct here means one endpoint. It also works with a remotely hosted guest or a recoverable owner behind that local endpoint.

For Sub Direct the host owner requests a policy such as
`%{lifetime: :vm_bound, containment: :tree, recovery: :none}`.
Acquire, retain the handle, observe actual containment, drain console channels and monitor the session. Only then authenticate the binding and attach the endpoint. Revoke on loss. Termination and cleanup observation are separate effects. The session skeleton links endpoint lifetime and monitors the channel. A trusted :bootstrap adapter must install console drain, monitor Sub and establish the authenticated binding under a finite deadline. No default bootstrap ships yet. Unresolved termination remains with Sub. Do not infer cleanup from supervisor exit.

For a recoverable Sub deployment add a sibling provider implementing Worker.Lifecycle.Provider and compose Worker.Owned. Reconcile before launching. Existing recovery reclaims old workloads. Resuming a surviving process would require a separate fenced adoption protocol. Neither route changes the client or requires a Sub-specific RPC binding.

## Deployment entry

Core.Deployment.plan/1 validates route and custody separately. Worker.Instance
is a temporary child with an explicit binary instance ID. Start one per
deployment. Call Instance.pin/2 with its PID to obtain target and context
options. Attached gRPC can use Snakepit.GRPC.Binding from the optional
extension. Other attached protocols supply a trusted binding explicitly.
Framing is independent of both the protocol and custody. No executor can
implicitly weaken deployment isolation. Sub bootstrap, CLI, bare ports and
embedded routes expose explicit :not_implemented errors until ready.
