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
