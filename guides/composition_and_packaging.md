# Composition, Blitz and Weld

**Release boundary.** Lite and Full must coexist in one dependency graph. Each shared OTP app, module and private asset has one source owner. The current flat Weld commands below exercise an isolated Full fixture only. Never ship that projection or rewrite a shared leaf to the Full root in a consumer release. Publication requires a detached mixed consumer with duplicate-owner checks. See [composition policy](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/20261219/lite.md).

## Native workspace

Use core/snakepit_lite as the starter dependency. Only Core is required. Add Worker for persistent endpoints. Select Sub or gRPC independently. Full core/snakepit additionally selects Managed, Pool, gRPC, Telemetry and SQLite. The root coordinates the workspace. No product implicitly starts a worker.

Each project keeps its own dependency/build context. The root uses Blitz for dependency-aware command scheduling and its documented isolation. It does not substitute a workspace-global dependency graph for Mix or silently share mutable build output. This costs some repeated compilation across consumers but keeps leaf tests honest. Blitz and Weld are development tools outside the product closure.

Run native compilation/tests in a leaf or through root `mix setup` and `mix ci`. `mix docs` fetches the composition's dependencies and renders the root README and guides. The canonical command and evidence definitions are in [build and release](build_and_release.md); these commands do not install system runtimes or publish packages.

## Flat product

`build_support/weld.exs` lists only the Full source projects and selects only `core/snakepit` as its root. Lite and Sub are deliberately outside this projection. Flat projection produces one `snakepit` package and surviving `:snakepit` OTP application. Internal component app identities disappear; module names, API contracts and explicitly constructed supervision do not change.

The artifact carries the neutral `.proto`, all merged library code and public guides. It carries no Python guest implementation. Private-asset lookup must follow actual surviving module/application ownership; code cannot rely on an absorbed `:snakepit_core` or `:snakepit_grpc` application existing after projection. Documentation files are planned through the supported Weld `files.docs` field, not an invented manifest `extras` option.

No new Hex package is created for a component. The initial candidate version is ordinary Mix metadata and is not a compatibility layer over an older implementation. A future small caller artifact would be a separate release choice; the initial flat package includes the whole closure even if a host starts no pool.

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

## Coexistence with Bridge

Source Bridge Runtime depends on Pit Core only. A source host using Bridge's default `Snakepit.Executor` includes Pit's composition explicitly. Published Bridge depends on this flat Pit product once. The ordinary downstream consumer fixture lives in Bridge because it can exercise both products, their private assets and actual generated Python calls in one consumer.

Native builds, full projection, exact Hex archives and live execution are different proofs. The wrappers invoke real Weld; they do not reconstruct a projected product with a bespoke copier. The detached consumer copies the resulting regular product trees to remove hidden source-tree access, then runs ordinary Mix. A signed candidate registry supplies the exact unpublished archives for the Hex lane. Neither lane was runnable in the authoring environment.

Sources: `0220_mix_composition_and_rebuild_spec.md`; `README_blitz.md`; `guides_blitz.zip::guides/downstream_integration.md`; `weld_guides.zip::guides/manifest_reference.md`; `weld_guides.zip::guides/consumer_repo_integration.md`; `med_fabric-20261128-112000(1).zip::build_support/weld.exs`.

See [foundation refinement](foundations.md) for operation-bound admission, resource-domain fences and optional profile boundaries. Earlier worker descriptions are specific to the worker profile.
