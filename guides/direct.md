# Direct worker composition · RFC 002 amendment

Depend on core/snakepit_worker and the selected binding. Add extensions/snakepit_sub only for local Sub custody. It follows the sibling source layout and Sub's Elixir 1.20 floor. The full Weld root is unchanged.

After authenticating a peer, start Worker.Endpoint with the chosen binding. Given a local target and endpoint PID, use the returned options directly with Bridge.

    {:ok, opts} = Snakepit.Worker.Direct.pin(target, endpoint)
    {:ok, ctx} = SnakeBridge.Context.new(target, opts)

The PID pin is host-local. Fence intersection happens again at endpoint admission. Never serialize the route. Direct here means one endpoint. It also works with a remotely hosted guest or a recoverable owner behind that local endpoint.

For Sub Direct the host owner requests a policy such as
`%{lifetime: :vm_bound, containment: :tree, recovery: :none}`.
Acquire, retain the handle, observe actual containment, drain console channels and monitor the session. Only then authenticate the binding and attach the endpoint. Revoke on loss. Termination and cleanup observation are separate effects. The adapter provides primitives only. Owner supervision, secret bootstrap, console drain and a Rust socket binding remain unimplemented.

For a recoverable Sub deployment add a sibling provider implementing Worker.Lifecycle.Provider and compose Worker.Owned. Reconcile before launching. Existing recovery reclaims old workloads. Resuming a surviving process would require a separate fenced adoption protocol. Neither route changes the client or requires a Sub-specific RPC binding.
