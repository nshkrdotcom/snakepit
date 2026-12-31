# Snakepit Direct

## Linked local clients

Snakepit.Direct.start_link/2 accepts a trusted launch map with id, exe, argv, catalog, digest and release. An optional `env` map supplies child-only values for local execution. The binding preserves the host SystemRoot on Windows. Remote profiles bind their own environment. Use await_ready/2 and context/1 to obtain a pinned target, executor and options. See the [generated consumer](https://github.com/nshkrdotcom/snakebridge/blob/main/guides/direct.md) for profile preparation. Each endpoint binds once to one asynchronous Sub session on the original VM. The serial gate rejects concurrent calls before mailbox delivery. Never retry unknown work. Stop returns separate custody evidence. Linked sessions run without lease renewal.

## Guest channels

The launch profile defaults to inherited stdio. On supported x86-64 and AArch64 Linux hosts, pass `channel: :local` to use an OTP abstract Unix socket with kernel PID and effective UID checks and mutual launch proofs. No relay is started. For Windows or explicit relay use, build `cargo build --locked --release --manifest-path native/Cargo.toml -p snakepit-local` and pass `channel: {:local, absolute_helper_path}`. Supply a trusted target executable. The helper uses an abstract Unix socket on Linux or an owner-only local named pipe on Windows. It verifies the kernel peer PID against custody and exchanges fresh one-use credentials over the private launch channels. Only bootstrap crosses guest stdin. Normal serial guest calls use the helper port and the local socket or pipe. Account for the helper process, copies and one full frame in each direction. No automatic reconnect or replay. A remote agent requires stdio.

## Independent custody

Include `snakepit_sub_ind` (which depends on `sub_ind_core`) and the consolidated `:sub` app (`apps/sub`). A local deployment configures its private namespace and approved `subd_ind` helper under `:sub`, and calls `SubInd.Local.client()`. A remote-only controller sets `config :sub, native: false` (or `SUB_NATIVE_MODE=none`) and calls `SubIndRemote.client/1` with an explicit agent route; it starts OTP SSL and needs no local guardian or Rust. The application supplies the client to the adapter. `Snakepit.Direct.start_link(profile, custody)` uses the same Worker.Guest endpoint as the linked client. The trusted custody map contains a SubInd client, a nonzero 16-byte namespace, the target containment and an exclusive absolute record path in private persistent storage. For agent execution provide the approved profile name and TLS client configuration. See the [deployment example](https://github.com/nshkrdotcom/snakebridge/blob/main/guides/direct.md#independent-custody).

The Independent adapter stores the exact anchor, claim and sensitive launch intent before preparation. The endpoint binds once and submits START once. Native custody and guest execution use separate leases (30 seconds by default). Admission requires the remaining call budget plus reserve (500 ms by default) to fit strictly within the conservative joint grant. A refresh is bounded by one configured lease interval and the guardian hard deadline. A call that cannot fit returns `:insufficient_lease` before dispatch. Renewal shares the serial lane, so a blocked call can expire.

Host and guest use their own monotonic clocks; the reserve is a margin for delay,
not clock synchronization or a real-time stop guarantee. A timer may be handled
after it is due. Before committing staged resources, the guest checks its
execution lease. Expiry skips commit and attempts abort. A successful check is
not an atomic commit deadline and cannot roll back effects already performed by
foreign code.

Stop requires native cleanup evidence. After fencing a lost controller, call `Snakepit.Direct.reclaim(custody)` to inspect and reclaim the original domain. An unavailable or unverifiable domain stays charged. Never restart, reuse a reference or infer the outcome of an interrupted call from an attachment receipt.

## Other profiles and outcomes

The default managed deployment requires an explicit `admission_policy`.
Supply `Evidence.bindings` as a trusted map from each exact operation/interface
pair to the one approved binding ID. Match `Grant.access.binding_id` to that entry,
the release, authority and actual request. Dynamic calls require an explicit
`admission_mode: :trusted_dynamic`. Scope controls keep their owner checks.

Direct resolves familiar presets or accepts host-supplied `Deployment.Transport`
and `Deployment.Custody` declarations. Core checks shape, required facilities,
isolation, resources and representations against `needs`. Select an explicit
binding and owner for custom mechanisms. Declarations never certify a live
deployment. A managed driver still verifies containment and authentication.

The authority uses the installed definition to assess the result. No caller validator is accepted.
Pit settles before worker publication. A correlated completed result with a
bad value remains completed with `:invalid_foreign_result`, no value and a
quarantine decision. A lost reply remains unknown. No outcome proves OS cleanup.
See [execution boundaries](execution_boundaries.md).


Select the source Mix dependency from a sibling project.

    {:snakepit, path: "../snakepit/core/snakepit"}

For process custody add the selected Sub adapter explicitly. A trusted backend implementing invoke/3 can execute an operation directly.

    target = %Snakepit.Core.Target{authority_id: "app", selector: {:backend, "local"}}
    {:ok, client} = Snakepit.Direct.bind(target, MyExecutor)
    outcome = Snakepit.Direct.invoke(client, request)
    :ok = Snakepit.Direct.stop(client)

This borrows a backend. Stop releases no external resources. The backend checks all requirements before dispatch and returns a correlated outcome. Missing evidence must reject. A CLI deployment prepares a command spec once and acquires custody per attempt. Embedded Rust requires a separate opt-in adapter. Both deployment adapters are deferred. Neither creates a resident endpoint.

## Future attached gRPC endpoints

The standalone `snakepit_grpc` extension is outside active QC. Its client API
for an explicitly attached compatible service is shown here for future work. The caller owns a DynamicSupervisor and each successful endpoint connection returns one pinned client.

    {:ok, host} = DynamicSupervisor.start_link(strategy: :one_for_one)
    {:ok, client} = Snakepit.Direct.connect(host,
      id: "reader", transport: :grpc, custody: :attached, catalog: catalog, admission_policy: policy, binding_options: grpc_options)
    outcome = Snakepit.Direct.invoke(client, request)
    :ok = Snakepit.Direct.stop(client)

Repeat connect for independent clients. No client registry, pool or auto-reconnect. A replacement needs a fresh pin. Use the same binding and options in Full via Snakepit.transport("reader", :grpc, catalog: catalog, admission_policy: policy, binding_options: grpc_options) and pass the returned worker entry to Snakepit.Runtime. Full supplies names, lifecycle and scheduling. Both call the same serial Endpoint. Guest language stays outside the transport.

## Custody

The linked profile uses inherited stdio on the original local VM. Stop requires final process-group confirmation on Linux and private Job confirmation on Windows. A root exit, lost connection or expired caller alone cannot prove cleanup. Independent custody requires an explicit provider. Managed recovery and independent execution require their own integration evidence. See the [custody port](custody_port.md) and [ownership](ownership.md) contracts.

## Host installation

Install `catalog: catalog` on each contract-bound authority. Dedicated
VM-bound Sub Direct copied calls use the installed approval by default.
Use `admission_policy: policy` for explicit restrictions, attached services,
scopes, delegation or shared hosts. `Core.Catalog.new(id, deployment_id, definitions)`
rejects duplicate pairs or binding IDs. Use a verified immutable release pin.
A host adapter implements `Core.Definition.lower/3` and `validate_result/2`.
Only the selected definition may construct the concrete dispatch. The adapter
must be deterministic, bounded and free of foreign effects.

For dynamic authorization the host calls `policy.(request, authority, access)` after resolution. Check
`access.principal`, the semantic input and the concrete `access.dispatch`,
binding, release and scope. Return independently established Evidence and an
exact Grant including that access. No caller field selects the principal.
A dedicated local application defaults to `Principal.local/0`. For shared
hosts install `principal_resolver: resolver` at startup. It receives `%{sender: sender, owner: owner}`. Validate the actual sender against the owner or an approved forwarder using host session state. Warmup uses the endpoint sender and `:warmup` owner. Return `{:ok, principal}` only for a current attested principal.
Reject absent or revoked sessions. Never derive identity from a user-provided PID.
Only trusted local forwarders preserve owner metadata. Untrusted clients must
enter through an authenticating host boundary.

Pool indexes contain pair membership by catalog ID, separate from eligibility
snapshots. The endpoint repeats selection and authorization on every attempt.
An invoke-only executor uses the same pure prepare, admission and assessment
steps without starting an endpoint. Named services and explicit trusted dynamic
endpoints take direct operations. Keep reserved cleanup on the resource API.

Run the local helper under the same trusted installation as its controller. A competing Linux process that finds the abstract address can consume the single connection and deny startup. Peer checks reject the wrong process. This configuration assumes a trusted local host. The controller drains replies and closes both pipes on loss. A full unread stdout can stall delivery, while the helper reactor continues observing peer loss, controller loss and the bounded output deadline. Port backpressure retains one unsent original frame until the same caller deadline; a lost channel ends the session. A lost response never authorizes replay.
