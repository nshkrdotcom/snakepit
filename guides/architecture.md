# Architecture and dependency boundaries

## Four architectures

**Logical architecture.** Core expresses the meaning of requests, outcomes, values and live references. An executor resolves a caller's target. An invoke-only backend needs no resident state. A persistent worker endpoint owns its execution state. A pool adds optional admission and selection. A binding communicates with the guest. Lifecycle authority creates and reclaims an external workload. These are separate responsibilities even when one package ships all of them.

**Source architecture.** `snakepit_core` has no dependencies. Worker and Pool depend only on Core. gRPC depends on Core and transport libraries. The composition app depends on all four. There is no Worker→gRPC, Pool→Worker, Pit→Bridge, or Core→effect-shell edge. Tests exercise those seams through Core behaviours. No `Code.ensure_loaded?` probe selects a hidden alternate architecture.

**Full service runtime.** The host explicitly adds `Snakepit.Runtime`. It owns the local Registry and a supervisor of independently configured endpoints/pools. An endpoint has a private dispatch task supervisor. The gRPC session owns transport renewal and the channel. Each pool has a coordinator and a private task supervisor. An owned endpoint additionally has a custodian/restart pair. Pure modules and Mix projects do not imply processes.

**Deployment architecture.** The first product places the Elixir authority on one BEAM node. Guests can be local or remote. They may be launched through a qualified lifecycle provider or attached under another operator's authority. Future caller-only, worker-host, or multi-owner deployments choose another composition from the same source contracts; this repository does not implement membership, consensus, or a cluster scheduler.

## Why each project exists

| Boundary | Independent consumer or constraint | What merging would cost |
|---|---|---|
| Core | Pure policy tests; Bridge runtime; a future thin executor | Caller code would acquire process/transport dependencies and local address assumptions. |
| Worker | One endpoint or several endpoints under an application/actor | Standalone execution would inherit queue/pool assumptions. |
| gRPC | An endpoint binding or independently implemented guest protocol | Worker would require one transport's libraries and reconnection semantics. |
| Pool | A selectable scheduling mechanism over an existing endpoint set | Every call would be forced through admission/selection even when the target is already known. |
| Composition | The current deployable host topology | Components would own application-global configuration or start each other implicitly. |

No further Mix split is justified for a codec, scope table, lifecycle provider, selection policy, or telemetry hook. Those have distinct semantics but no independent dependency/consumer closure in this initial product. No new published package is required for any internal boundary.

The named behaviours earn different ports: `Core.Executor` accepts portable targets; `Core.Service` accepts an effect-local service reference after resolution; `Core.Binding` performs communication. Core declares these contracts without performing their effects. This avoids an impure dispatcher hidden inside a supposedly pure core.

## Source and product closures

| Role | Native source closure | Initial published closure |
|---|---|---|
| Pure execution modelling | Core | Snakepit product, if using Hex |
| Custom caller/selector | Core plus consumer executor | Snakepit product |
| Standalone endpoint with custom binding | Worker + Core + custom binding | Snakepit product |
| Attached gRPC endpoint | Worker + gRPC + Core | Snakepit product |
| Pool over consumer-supplied executor | Pool + Core + consumer executor | Snakepit product |
| Initial host | Core + Worker + gRPC + Pool + composition | Snakepit product |
| Bridge runtime consumer | Bridge Runtime + Core + chosen executor | SnakeBridge + Snakepit products |
| Offline compiler | Bridge Compiler only | SnakeBridge + Snakepit products if using the current flat release |

The final row is a real packaging cost, not a hidden dependency leak in the compiler. A later thin artifact can use the existing source closure without extracting code from an intertwined monolith. It would be a new release decision, not something Weld has already accomplished.

## Pure core means deterministic ownership-free code

Core structs may contain immutable state. A reducer accepts old state and an explicit event, then returns new state. It does not own mutable state, call a clock, generate an ID, read an environment, launch Python, use ETS, or spawn a process. Time and identity originate in effect shells and enter pure decisions as data.

`Attempt` distinguishes a call admitted but not sent from one possibly dispatched. It does not decide worker retirement. `Value` validates and encodes neutral values with explicit bounds and unambiguous tags. Python tuple/dictionary/object meaning stays in Bridge.


## Structural eligibility and configuration

Core also declares pure `Requirements` and `Eligibility` data and optional observation ports. The Worker publishes structural facts, not reservations; the Pool filters candidates and maintains its own bounded reservation accounting. Endpoint performs authoritative admission again. Composition owns restart-stable Runtime references and explicit topology configuration. Worker and Pool have dependency-free synchronous observation sink hooks; composition declares Telemetry directly. No application-wide project OS environment variables configure these mechanisms.

Sources: `0220_mix_composition_and_rebuild_spec.md`; `snake20261127.zip::snakepit_bridge_slop_report/0005_what_about_weld.md`; `snake20261127.zip::snakepit_bridge_slop_report/0006_why_decompose.md`; `snake20261128.zip::snake/historical_designs/06_alternative_runtimes_and_distribution/ferrousbridge/01_c_snakebridge_dependency_analysis.md`.

See [foundation refinement](foundations.md) for operation-bound admission, resource-domain fences and optional profile boundaries. Earlier worker descriptions are specific to the worker profile.
