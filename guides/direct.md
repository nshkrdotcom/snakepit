# Snakepit Lite

Select the source Mix dependency from a sibling project.

    {:snakepit_lite, path: "../snakepit/core/snakepit_lite"}

Add snakepit_grpc for gRPC or snakepit_sub for managed local custody. Lite itself includes only Core and Worker. The caller owns a DynamicSupervisor and each successful connect returns one pinned client.

    {:ok, host} = DynamicSupervisor.start_link(strategy: :one_for_one)
    {:ok, client} = Snakepit.Lite.connect(host,
      id: "reader", transport: :grpc, custody: :attached, binding_options: grpc_options)
    outcome = Snakepit.Lite.invoke(client, request)
    :ok = Snakepit.Lite.stop(client)

Repeat connect for independent clients. No client registry, pool or auto-reconnect. A replacement needs a fresh pin. Use the same binding and options in Full via Snakepit.transport("reader", :grpc, binding_options: grpc_options) and pass the returned worker entry to Snakepit.Runtime. Full supplies names, lifecycle and scheduling. Both call the same serial Endpoint. Guest language stays outside the transport.

## Custody

Managed defaults select :socket and :sub_direct. The host adds extensions/snakepit_sub, an executable, containment requirement and trusted bootstrap adapter. Built-in managed bootstrap, sockets, CLI and embedded backends are pending. Missing choices return a typed :not_implemented error. A stronger tree requirement must be satisfied before releasing credentials. A running process does not establish peer identity. Authentication must bind the peer to the approved launch. Use explicit bounded drainage and revoke on owner or channel death.

Sub Direct owns a Windows Job or a Linux root. Unconfirmed cleanup retains debt. No visible process replacement is safe merely because a supervisor exited. Lite rejects :sub_independent. Full recovery belongs to core/snakepit_managed and requires a future public Sub provider. Until then, an existing independent service may be attached under external authority. Reclaim remains distinct from adoption.

Remote guest addresses work with a local authority. The optional Core.Placement contract spends remaining budget, checks authority and hop bounds, and correlates settlement. It starts no service and never sends a request. See [architecture](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/20261219/lite.md).
