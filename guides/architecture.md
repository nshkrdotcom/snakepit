# Architecture and dependency boundaries

## Execution and composition

**Logical architecture.** Core expresses the meaning of requests, outcomes, values and live references. An executor resolves a caller's target. An invoke-only backend needs no resident state. A persistent worker endpoint owns its execution state. A pool adds optional admission and selection. A binding communicates with the guest. Lifecycle authority creates and reclaims an external workload. These are separate responsibilities even when one package ships all of them.

The [package graph](composition_and_packaging.md) has two independent choices. Select custody with one or both Sub adapters. Select scheduling by using a pinned worker or supplying members to Pool. The worker and pool depend only on Core. Each adapter depends on the worker, Core, SubCore and its selected product. The future gRPC and Jobs extensions retain their separate transport and storage boundaries; neither belongs to active QC. Pit never depends on Bridge.

**Serial guest execution.** The host supplies a provider and an approved profile. Worker.Guest owns dispatch, publication, grants and cleanup. Under ordinary VM-bound stdio custody each client adds one worker and one Sub session with one Port after applications have started. The Sub application baseline includes its registry and supervisors. The optional local relay adds a data Port and native helper. Under Independent custody a connection owner handles transport messages and deadlines for a local or authenticated TLS-agent route. Both custody profiles use the same serial guest protocol. The scheduler obtains a one-shot reservation on the same gate as a pinned call. It adds one coordinator and no per-call task.

**Attached services.** Add snakepit_runtime for named local authority resolution and managed endpoints. The host supervises the Runtime. An attached endpoint has its own dispatch supervisor. Its binding owns communication. The future standalone gRPC extension has its own channel and renewal owner. The attached profile does not grant process ownership. The host must supply lifecycle authority explicitly.

**Deployment architecture.** The first product places the Elixir authority on one BEAM node. Guests can be local or remote. They may be launched through a qualified lifecycle provider or attached under another operator's authority. Future caller-only, worker-host, or multi-owner deployments choose another composition from the same source contracts; this repository does not implement membership, consensus, or a cluster scheduler.

## Why each project exists

| Boundary | Independent consumer or constraint | What merging would cost |
|---|---|---|
| Core | Pure policy tests; Bridge runtime; a future thin executor | Caller code would acquire process/transport dependencies and local address assumptions. |
| Worker | One endpoint or several endpoints under an application/actor | Standalone execution would inherit queue/pool assumptions. |
| Future gRPC | An endpoint binding or independently implemented guest protocol | Worker would require one transport's libraries and reconnection semantics. |
| Pool | A selectable scheduling mechanism over an existing endpoint set | Every call would be forced through admission/selection even when the target is already known. |
| Composition | The current deployable host topology | Components would own application-global configuration or start each other implicitly. |

No further Mix split is justified for a codec, scope table, lifecycle provider, selection policy, or telemetry hook. Those have distinct semantics but no independent dependency/consumer closure in this initial product. No new published package is required for any internal boundary.

The named behaviours earn different ports: `Core.Executor` accepts portable targets; `Core.Service` accepts an effect-local service reference after resolution; `Core.Binding` performs communication. Core declares these contracts without performing their effects. This avoids an impure dispatcher hidden inside a supposedly pure core.

## Source and product closures

| Role | Native source closure | Selected packages |
|---|---|---|
| Copied calls | Core and a host executor | `snakepit_core` |
| Persistent endpoints | Worker with an explicit binding | `snakepit` plus the binding |
| Direct | Direct acquisition | `snakepit` and selected extensions |
| Full | Supervision and optional pools | `snakepit_runtime`, the selected binding and optional `snakepit_pool` |


## Pure core means deterministic ownership-free code

Core semantic structs may contain immutable state. A reducer accepts old state and an explicit event, then returns new state. It does not own mutable state, call a clock, generate an ID, read an environment, launch Python, use ETS, or spawn a process. Time and identity originate in effect shells and enter pure decisions as data. The internal inbox is separate, explicitly impure OTP infrastructure in the Core package, shared by standalone Pool and Worker; it owns bounded ETS cells and aliases only when a caller installs it.

`Attempt` distinguishes a call admitted but not sent from one possibly dispatched. It does not decide worker retirement. `Value` validates and encodes neutral values with explicit bounds and unambiguous tags. Python tuple/dictionary/object meaning stays in Bridge.


## Structural eligibility and configuration

Core also declares pure `Requirements` and `Eligibility` data and optional observation ports. The Worker publishes structural facts, not reservations; the Pool filters candidates and maintains its own bounded reservation accounting. Endpoint performs authoritative admission again. Composition owns restart-stable Runtime references and explicit topology configuration. Worker and Pool have dependency-free synchronous observation sink hooks; composition declares Telemetry directly. No application-wide project OS environment variables configure these mechanisms.



See [foundation refinement](foundations.md) for operation-bound admission, resource-domain fences and optional profile boundaries. Earlier worker descriptions are specific to the worker profile.
