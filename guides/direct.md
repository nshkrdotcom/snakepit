# Direct execution

`Snakepit.Direct.start_link(profile, custody)` selects an explicit provider. `profile` supplies the reviewed Catalog, release/deployment digests, static handler descriptor, authenticated session-principal policy, arguments, environment, interaction and channel. `custody` names the provider and native route or original intent owner. It is not inferred from the channel.

`Direct.context(pid)` returns the original target, executor and bounded inlet options. The same context remains tied to one workload incarnation. `Direct.member(pid)` supplies scheduling metadata; Pool still rechecks the final authority at dispatch. Runtime composition can select one worker or an explicit pool.

The default channel is `:stdio`. A selected local channel is `:local` on supported Linux socket ABIs or `{:local, absolute_helper_path}` for a native helper. Application TLS is `{:carrier, Snakepit.Carrier.TLS, closed_route_map}` with explicit transport credentials/trust references. Preparation reserves the carrier before acquisition; binding pins the acquired peer afterwards. A prepared listener must not publish a ready frame before acquired-peer binding.

For verified Local Direct managed stdio only, the installed guest transport may select `qualified_linked_custody: true`. Independent and Remote Direct installations use a separate managed grant; local/TLS conversations use fixed finite grants. Copying a Local Direct permission into another installation is invalid. Native Direct CHALLENGE/PING ownership belongs to Sub and does not become an Independent renewal lease.

An external PG3 service is installed through `Snakepit.Binding.Guest` behind Endpoint, with an explicit authenticated principal and host admission policy. Its SDK factory runs after authentication. It does not create Sub handles or grant Endpoint external process control.

The complete twelve-configuration linked matrix and target-native renewal joins are still ordinary implementation/qualification work in this candidate. See [verification](verification.md); no unsupported result counts as a positive cell.

For a directly started attached Guest, call `Snakepit.Worker.Endpoint.prepare_options/1`
once in the stable host. Retain that value across restarts. A child specification
performs this step for supervised workers. The prepared capability fixes the
authority and worker. Replacing it cannot reconcile an old connection.
