# Snakepit Lite

## Admission, profiles and outcomes

The default managed deployment requires an explicit `admission_policy`.
Supply `Evidence.bindings` as a trusted map from each exact operation/interface
pair to the one approved binding ID. Match `Grant.binding_id` to that entry,
the release, authority and actual request. Dynamic calls require an explicit
`admission_mode: :trusted_dynamic`. Scope controls keep their owner checks.

Lite resolves familiar presets or accepts host-supplied `Deployment.Transport`
and `Deployment.Custody` declarations. Core checks shape, required facilities,
isolation, resources and representations against `needs`. Select an explicit
binding and owner for custom mechanisms. Declarations never certify a live
deployment. A managed driver still verifies containment and authentication.

Use the local `result_check` executor option for bounded semantic validation.
Pit settles before worker publication. A correlated completed result with a
bad value remains completed with `:invalid_foreign_result`, no value and a
quarantine decision. A lost reply remains unknown. No outcome proves OS cleanup.
See the [decision record](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/contract-ownership.md).


Select the source Mix dependency from a sibling project.

    {:snakepit_lite, path: "../snakepit/core/snakepit_lite"}

Only Core is required. A trusted backend implementing invoke/3 can execute an operation directly.

    target = %Snakepit.Core.Target{authority_id: "app", selector: {:backend, "local"}}
    {:ok, client} = Snakepit.Lite.bind(target, MyExecutor)
    outcome = Snakepit.Lite.invoke(client, request)
    :ok = Snakepit.Lite.stop(client)

This borrows a backend. Stop releases no external resources. The backend checks all requirements before dispatch and returns a correlated outcome. Missing evidence must reject. A CLI deployment prepares a command spec once and acquires custody per attempt. Embedded Rust requires a separate opt-in adapter. Both deployment adapters are deferred. Neither creates a resident endpoint.

## Persistent endpoints

Add snakepit_worker for endpoint connections and snakepit_grpc for gRPC or snakepit_sub for managed local custody. The caller owns a DynamicSupervisor and each successful endpoint connection returns one pinned client.

    {:ok, host} = DynamicSupervisor.start_link(strategy: :one_for_one)
    {:ok, client} = Snakepit.Lite.connect(host,
      id: "reader", transport: :grpc, custody: :attached, admission_policy: policy, binding_options: grpc_options)
    outcome = Snakepit.Lite.invoke(client, request)
    :ok = Snakepit.Lite.stop(client)

Repeat connect for independent clients. No client registry, pool or auto-reconnect. A replacement needs a fresh pin. Use the same binding and options in Full via Snakepit.transport("reader", :grpc, admission_policy: policy, binding_options: grpc_options) and pass the returned worker entry to Snakepit.Runtime. Full supplies names, lifecycle and scheduling. Both call the same serial Endpoint. Guest language stays outside the transport.

## Custody

Managed defaults select :socket and :sub_direct. The host adds extensions/snakepit_sub, an executable, containment requirement and trusted bootstrap adapter. Built-in managed bootstrap, sockets, CLI and embedded backends are pending. Missing choices return a typed :not_implemented error. A stronger tree requirement must be satisfied before releasing credentials. A running process does not establish peer identity. Authentication must bind the peer to the approved launch. Use explicit bounded drainage and revoke on owner or channel death.

Sub Direct owns a Windows Job or a Linux root. Unconfirmed cleanup retains debt. No visible process replacement is safe merely because a supervisor exited. Lite rejects :sub_independent. Full recovery belongs to core/snakepit_managed and requires a future public Sub provider. Until then, an existing independent service may be attached under external authority. Reclaim remains distinct from adoption.

Remote guest addresses work with a local authority. The optional Core.Placement contract spends remaining budget, checks authority and hop bounds, and correlates settlement. It starts no service and never sends a request. See [architecture](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/20261219/lite.md).
