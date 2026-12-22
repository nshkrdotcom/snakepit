# Composition and canonical ownership

Direct selects Core, Worker and the Sub adapter. Managed is optional. Full adds Managed, Pool, gRPC, SubInd and telemetry. Jobs owns storage separately.

| Library apps and future package names |
|---|
| `snakepit_core` |
| `snakepit_worker` |
| `snakepit_pool` |
| `snakepit_managed` |
| `snakepit_grpc` |
| `snakepit_sub` |
| `snakepit_direct` |
| `snakepit` |
| `snakepit_jobs` |

Keep one package per library app in this graph. Sibling path dependencies
remain source-only. Publication must preserve each edge, optional flag and
private asset owner when resolving versioned packages. Never flatten Full
or redirect a Direct or Core edge to Full. Blitz remains workspace tooling.
The four-root consumer is in SnakeBridge. Release assembly is deferred.

## Host topology is explicit

The host chooses an authority ID, workers, optional pools and optional lifecycle stores. Worker IDs and pool IDs are unique within their roles. Owned intent IDs are unique across the topology, including different stores; validation runs before recovery effects. Several independent host authorities using one Systemd manager must also choose globally distinct intent IDs and exclusive stores.

A lifecycle store is declared independently of desired workers:

```elixir
{Snakepit.Runtime,
 authority_id: "analysis",
 lifecycle_stores: [
   [id: "local", provider: Snakepit.Worker.Systemd,
    provider_options: [record_dir: "/var/lib/analysis/worker-intents"]]
 ],
 workers: [
   [id: "python-a", binding: Snakepit.GRPC.Binding, catalog: catalog, admission_policy: policy,
    binding_options: binding_options,
    lifecycle: [store: "local", intent: launch_intent]]
 ],
 pools: [
   [id: "batch", workers: ["python-a"], max_active: 1, max_queue: 32]
 ]}
```

Here `binding_options` is the authenticated connection policy, and `launch_intent` is the provider's immutable bounded launch specification. They are intentionally different: an address provides no launch authority. Bridge's guest profile can produce a Python command; another runtime may supply another command. An attached worker simply omits `lifecycle`. A direct topology uses `pools: []`.

Recovery scans retained stores even with an empty worker list. Do not remove a store declaration until its old workloads are positively retired. The host owns that configuration lifecycle; a removed unknown path cannot be recovered by inference. A standalone host using `Worker.Owned` directly must provide the same prelaunch reconciliation and unique-identity guarantees.

