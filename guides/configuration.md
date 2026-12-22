# Explicit configuration

No project-specific OS environment variable is required or consulted for topology, admission, lifecycle, provider selection or publication. Pass validated keyword options and local runtime references explicitly. Host-wide native dependency configuration (notably `config :grpc, max_message_length: ...`) belongs to the consuming application's configuration boundary. Use application environment only for genuinely application-wide configuration. Standard Mix/Hex and OS conventions remain standard tooling, not product configuration.

```elixir
opts = [name: MyHost.Runtime, registry: MyHost.Registry,
        authority_id: "analysis", workers: [...], pools: []]
# Host supervises {Snakepit.Runtime, opts}
ref = Snakepit.Runtime.ref(opts)
Snakepit.describe(Snakepit.worker("gpu", authority_id: "analysis"), runtime: ref)
```

Declare lifecycle stores, provider options, credentials and limits explicitly. A Systemd `environment_file` is an optional external workload integration, not configuration for Snakepit. Environment values needed by an external process belong to that process only. No implicit provider selection, directory-driven mode switch, global registry lookup outside the selected resolver or ambient topology defaults beyond the documented convenience names. Observability uses explicit sinks; composition uses ordinary synchronous Telemetry.

## Resolved startup controls

Host topology is immutable for each runtime instance. Explicit instance values replace
owner defaults; collections replace rather than recursively merge. Runtime validates
endpoint and built-in pool options before reconciliation and checks Systemd intent and
gRPC configuration before worker launch. A direct leaf uses its own validation.

| Owner | Inputs and defaults |
|---|---|
| Core | `Request.default_budget_ms/0` = 5,000 ms; positive remaining budget at most 86,400,000 ms. |
| Runtime | Explicit `workers`, `pools`, `lifecycle_stores`; omitted lists are empty. `allow_shared_workers: false`; names and authority scoped per instance. |
| Endpoint | Explicit `id`, `authority_id`, `binding`, `binding_options`; `ownership: :attached`; `max_scopes: 1024`; `max_budget_ms` = Core maximum; `start_timeout: 60000` ms. Optional labels, resource facts, profile, warmup, telemetry sink. |
| Pool | Explicit worker targets/executor; `max_active` defaults to member count; `max_queue: 128` (0 disables waiting); default round-robin. |
| gRPC | Explicit endpoint, worker and token file; TLS unless explicit insecure loopback. `connect_timeout_ms: 5000`, `session_ttl_ms: 30000` (300–300000), `max_frame_bytes: 8388608` (4096–8388608). Driver ceiling is a host dependency setting. |
| Systemd | Explicit record directory, user, absolute argv, memory/task limits; `max_records: 1024`, `reconcile_timeout_ms: 60000`, `stop_timeout_ms: 5000`. Record format `snakepit.systemd.intent/1`. |

No opt-in permits uncertain same-incarnation reuse. Planned owned retirement is
requested through endpoint drain; lifecycle can reclaim after loss or retry
physical reclamation, not replay guest finalizers. The launch secret is transient,
not a persisted config value. Status excludes credentials and payloads.

See [foundation refinement](foundations.md) for operation-bound admission, resource-domain fences and optional profile boundaries. Earlier worker descriptions are specific to the worker profile.
