# Locality, time, and trace identity

## The boundary already exists in Core

`Core.Target` contains `authority_id`, `selector`, and `node`. The selector is a worker, a pool, or a consumer-defined kind with an opaque ID. The initial composition fills omitted `node` with `:local`. Core merely validates this data; it does not call `Node`, `:rpc`, Registry, or a transport.

| Item | Meaning | Initial tie-off |
|---|---|---|
| `Target.node` | Placement of the Elixir execution authority | `:local`; a different selector is rejected explicitly by `Snakepit.Executor`. |
| `Target.authority_id` | Stable configured identity of an execution authority | Namespace in one local Registry. |
| Endpoint ID | Logical worker selection | Explicit host configuration; no discovery service. |
| Guest endpoint | TCP address/TLS policy used by a binding | Local or arbitrary authenticated network host now. |
| Authority epoch | One endpoint authority lifetime | Generated when its effect shell starts/restarts. |
| Guest incarnation | One actual guest lifetime | Negotiated at connection; checked on every operation. |
| Scope/handle | Live reference owned by one endpoint/session/owner | No migration, failover, or resurrection. |

A future executor can map `node`/authority to a remote management protocol without changing Python operation lowering, the semantic outcome categories, or the trace fields. It must supply authentication, owner-session leases/fences, remaining-budget propagation, bounded admission and partition outcomes. This design deliberately does not pick BEAM distribution, RPC routing, membership, or consensus for it.

A target names the **selection authority**; a scope names the **endpoint authority** that owns its resources. Those coincide in the initial single-authority topology, but a pool or custom selector may later route to another authority. Bridge must not require equality for such targets. Direct worker targets can check authority and worker identity locally; pool membership belongs to the selector.

A portable descriptor is not a promise that the referenced heap is transferable. A remote owner failure can make a handle permanently stale. A new scheduler or replicated log cannot recreate an arbitrary Python heap. No field silently substitutes a PID, local socket path, pointer, or local monotonic clock value for a portable identity.

## Time budgets

Only a bounded remaining duration crosses a wire boundary. Each effect shell
captures its own local monotonic start and deadline. Queueing, connection work
and execution consume that budget. The forwarded budget never grows. A guest
uses its own monotonic clock; a future compatible gRPC service must additionally use the
smaller of its RPC and request budgets. Local handoffs may retain the original
absolute deadline because they share the same clock domain.

An expired unsent call is rejected. A timed-out dispatched call is unknown unless definitive settlement already won. Clock values are not compared between BEAM nodes or between BEAM and Python. A stale Context does not carry an absolute deadline from a process that created it minutes earlier.

## Causality

`Core.Trace` is present on Request and Outcome. A supplied `trace_id` survives
the generated wrapper, Bridge lowering, executor, optional pool, endpoint,
selected binding and guest response. Request and attempt IDs are preserved
alongside it. Scope controls and cleanup retain their own causal trace;
independent cleanup work must state its cause rather than pretending to be a
successful original call.

The composition's trace constructor emits conventional random hexadecimal trace/span IDs. Core accepts bounded opaque identifiers, so a host may supply its existing tracing context. Parent span and bounded metadata remain explicit. Bridge opens a fresh root per top-level call or a child span under an explicit context. The dispatch path preserves that span. Core.Trace.correlation/1 projects the same IDs for logs and durable jobs. The future Jobs extension returns the stored projection through Jobs.status/2. An OpenTelemetry integration may create child spans with the same root trace and explicit parent relationships. It must not silently replace the trace at each hop.

| Identity | Purpose | Must not be used as |
|---|---|---|
| Trace ID | End-to-end causality and diagnostics | Authentication, ownership, or deduplication |
| Request ID | One caller invocation | Proof of execution or durable job acceptance |
| Attempt ID | One possible dispatch | Exactly-once protection |
| Session/incarnation | Authority and live-resource fencing | A trace or a route to a replacement heap |
| Owner ID | Opaque resource-owner identity | A serialized PID or user-supplied authorization proof |

Do not log payloads, bearer tokens, TLS secrets or object reprs as default trace
attributes. Error and trace metadata are bounded by the contract. Exporting spans
and metrics is an observer integration; it cannot establish execution truth.
Contract tests and live consumers own propagation witnesses. Record their actual
host results through the [verification gates](verification.md). The application
selects its production tracing backend explicitly.

## What distribution work would add

The extension is an executor/composition outside Core: authenticated remote authority routing, remote-owner liveness, explicit fencing and failure detection, and deployment-specific placement. That work must preserve the existing scope and unknown-outcome semantics. It must not add hidden automatic replay or equate loss of a node connection with guest termination. Local `caller:` metadata is translated into an authenticated owner session at that boundary, never serialized directly.

Sources: `0200_architecture_requirements.md`; `0220_mix_composition_and_rebuild_spec.md`; `snake20261128.zip::snake/historical_designs/06_alternative_runtimes_and_distribution/snakepit_refactor_nexus/0007_state_consensus_isolation.md`; `snake20261128.zip::snake/historical_designs/06_alternative_runtimes_and_distribution/elixir_py/0240_claude.md`.
