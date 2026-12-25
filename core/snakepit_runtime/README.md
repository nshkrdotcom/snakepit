# Snakepit composition

For development, compare a single generated client with pooling disabled against [Direct](../../guides/direct.md). The controller owns admission even when the native execution host is remote.

This project depends on Core and Worker and declares Pool as optional. A host
selects its transport and custody providers independently; Runtime does not pull
in gRPC or either Sub provider. Application loading starts no worker topology.
A host explicitly adds `Snakepit.Runtime` to its supervision tree.

`Snakepit.Config` validates the topology before effects. `Runtime` reconciles declared lifecycle stores and supervises a Registry plus independent endpoint/pool children. An owned endpoint and lifecycle custodian are one restart unit. `Executor` resolves portable targets to local services. `Snakepit` supplies constructors and the ordinary public façade. These modules belong to one project because they implement one host composition and share its defaults and registration contract.

Multiple direct workers and multiple independently configured pools can coexist. A local authority can reach remote Python workers through the binding. The optional Core node selector defaults to `:local`; nonlocal Elixir authority routing is explicitly unsupported by this executor.

The [repository README](../../README.md) and [guides](../../guides/architecture.md) define the public composition. `mix docs` in this project includes the repository guides. `mix test` exercises the façade through deterministic bindings; Bridge exercises the linked execution path with pooling disabled in its Full consumer. See [verification](../../guides/verification.md).
