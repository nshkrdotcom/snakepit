# Supervision, ownership, and reclamation

## Initial supervision

```mermaid
flowchart TD
  H["Host supervisor"] --> R["Snakepit.Runtime: rest_for_one"]
  R --> G["Local Registry"]
  R --> C["Children: one_for_one"]
  C --> W["Attached endpoint"]
  C --> O["Owned pair: one_for_all"]
  C --> P["Pool coordinator"]
  O --> L["Lifecycle custodian"]
  O --> E["Owned endpoint"]
```

Endpoints and pools own private task supervisors for bounded dispatch. A gRPC session process belongs to its endpoint and owns channel renewal. These effect processes are not mirrored by a process per immutable Core struct, Mix app, scope, or handle.

Registry loss restarts the dependent children: their old local resolution and ownership authority is gone. An individual endpoint failure restarts only that endpoint or owned pair. A pool failure restarts its coordinator/task domain without restarting its endpoint members. This is ordinary OTP crash isolation around specific lost authority, not a whole-pool reset used to compensate for several inconsistent state stores.

Startup validates topology, including globally unique owned intent IDs, then reconciles the durable records of every explicitly declared `lifecycle_stores` entry before starting new workloads. This barrier includes records whose worker was removed from configuration, even when no desired workers remain. A store declaration must remain until its obligations are positively retired; two active authorities must not share it. Unproven reconciliation aborts startup.

An unavailable attached endpoint can remain as an unstarted child specification while healthy siblings start. An established owned pair whose endpoint cannot connect retains its custodian and requests reclamation; only its endpoint child remains unavailable. If the Owned unit itself cannot establish a live custodian—such as an init timeout after launch acceptance—the composition startup fails. It cannot claim a running cohort with no custody authority. Durable evidence remains for cold recovery; startup failure is not proof that a workload stopped. `Snakepit.status/1` reports safe custody facts if only the custodian remains. Runtime startup therefore establishes topology ownership, not readiness of every guest.

`Snakepit.start_worker/1` retries a configured unstarted attached worker. A retained owned pair is replaced using `restart_worker/1`, which first runs its bounded shutdown path and then rechecks provider evidence. `restart_worker/1` explicitly replaces one authority, invalidating its old scopes. It never replays an operation. Supervision restart intensity limits repeated process crashes; this skeleton does not add an independent autoscaler, health database, or background placement service.

## State owners

| State/resource | Sole owner | Loss/recovery rule |
|---|---|---|
| Target resolution | Initial composition Registry | Rebuild from explicit topology; restart dependents if Registry is lost. |
| Queue and reservation | One pool coordinator | Drop on coordinator loss. Caller may observe unknown after submission. |
| Guest execution gate and attempt | One endpoint | Unknown if its authority disappears without a matching result; new authority fences old resources. |
| Scope → local owner monitor | Endpoint | Owner death initiates guest cleanup; passing a descriptor does not transfer ownership. |
| Python object strong references/cursors | Guest semantic table | Exact scope ownership; transactional result publication; close/release or fenced guest loss. |
| gRPC channel and session lease | Binding session | Authenticate/re-negotiate; no execution replay or implicit resource resume. |
| External containment identity and recovery record | Lifecycle provider/custodian | Durable intent before launch; reconcile original workload; replacement only after proof. |
| Generated source generation | Explicit build output selected by host | Immutable directory plus verified manifest; unrelated to worker lifetime. |

## Attached workers

Attachment owns communication and protocol-scoped resources only. Another operator owns the process/container/service. Snakepit may reject new calls, request scoped cleanup, close the session, or quarantine. It must never infer OS kill authority from an address, a PID returned by a guest, a timeout, or the word “worker.”

A post-dispatch failure leaves execution unknown and the endpoint ineligible. Closing a transport is not cessation. The guest's exclusive session expires or closes for admission, then cleans resources only once execution is quiescent. A hung call or finalizer can keep it unavailable; the external owner must stop or replace that guest. A changed incarnation invalidates all prior resources even at the same address. The initial profile deliberately does not implement same-incarnation recovery after uncertainty.

## Owned workers

`Worker.Owned` is one endpoint plus one lifecycle custodian in a `one_for_all` supervisor. This extra supervisor is earned: a new endpoint cannot accidentally retain the old custodian's physical receipt, and a dead custodian cannot leave an endpoint admitting against an unowned claim. Pools are outside this restart unit.

The `Lifecycle.Provider` contract is executable code. A provider must:

1. Reconcile its host's recorded workloads at cold start, including configuration removals.
2. Persist an immutable, recoverable intent before creation.
3. Inspect the containment identity across the “creation accepted, receipt lost” window.
4. Reclaim that original workload idempotently and return `:gone` only with evidence.

Orderly shutdown traps exits and makes a bounded best-effort cleanup attempt (10 seconds by default). An exhausted budget, abrupt death or failed proof leaves the durable record for recovery. A task exit or process exit code is insufficient proof for descendants. Failure to establish proof retains the capacity obligation and blocks replacement. Retirement leaves the endpoint quarantined and the custodian reporting reclaiming/gone/error; replacement is an explicit host action. Reconnecting an owned endpoint without renewing its custody pair is rejected.

## Concrete optional Systemd provider

`Snakepit.Worker.Systemd` supplies the first concrete owned provider. It requires a system manager, unified cgroup v2, systemd 254 or newer, GNU controller utilities, a private record directory, explicit service user, and permission to manage the unit. These are requirements of **this provider**, not of Snakepit attachment, Core, Pool, or other providers.

The intent includes a stable ID, absolute command/argv, and explicit `memory_max_bytes` and `max_tasks` (or those bounds in provider options). The unit name/cgroup and specification digest are known before launch. The provider records intent durably, uses `Type=exec`, `ExitType=cgroup`, `KillMode=control-group`, and verifies the configured limits and invocation identity. Control calls have bounded time/output. Positive no-job evidence together with stopped unit state and empty recursive cgroup membership or validated absence is reclamation evidence; an unrelated reused PID is never evidence.

`Type=exec` establishes process execution, not protocol readiness. `Binding.connect/1` has a separate finite readiness/Hello budget. Owned startup can therefore wait for the configured guest without confusing a process receipt with a healthy Python session.

The Runtime acquires two Linux abstract Unix socket addresses before Systemd reconciliation. One covers the actual directory device/inode and one covers the manager namespace. Run all cooperating controllers of a manager in the same host network namespace and keep the directory identity stable. The runtime supervisor owns the sockets for the entire custody lifetime. Standalone compositions call `Systemd.acquire/1` in their long-lived supervisor and pass its returned options through reconciliation and each lifecycle child. A revoked optional authority predicate can further restrict operations.

Each start or stop writes a boot-identified command marker and syncs the directory before invoking the manager. A missing acknowledgement leaves the marker next to the intent and blocks replacement. On a later boot the old manager command can no longer arrive. Reconciliation removes its marker and still verifies the original unit and containment. Preserve unresolved records during incident investigation.

The Systemd implementation, deterministic plan/evidence tests, and an opt-in real host integration gate are included. Actual system-manager/reclamation qualification was not possible in the authoring environment.

## Failure cases that determine the tree

| Failure | Effect |
|---|---|
| Caller dies while queued | Remove queue entry and monitor; nothing executes. |
| Caller dies during guest execution | Unknown; quarantine; independently request owned reclamation if authorized. |
| Idle scope owner dies | Endpoint retains cleanup responsibility until guest acknowledgement or quarantine/retirement. Cleanup retains causal trace. |
| Pool coordinator dies | Queue/reservations lost; endpoint scopes survive if endpoint and owner survive. |
| Attached endpoint dies | New authority/session; old descriptors cannot revive. External workload remains externally owned. |
| Owned endpoint/custodian dies | Restart the pair; inspect/reclaim durable workload before a replacement launch. |
| Host dies after manager accepts launch | Deterministic recorded containment identity remains discoverable without the lost receipt. |
| Configuration omits a previous owned worker | Cold-start provider reconciliation still accounts for its record. |


## Isolated composition, inventory and portable development

Each Runtime may use explicitly distinct supervisor and Registry names. `Snakepit.Runtime.Ref` holds authority ID and Registry only; `Children` is registered under `:runtime_children` inside that Registry. Management and execution resolve current PIDs rather than retaining supervisor PIDs across restarts. No dynamic atoms are created. Pool membership is disjoint by default; `allow_shared_workers: true` explicitly permits overlap. Physical admission remains endpoint-owned.

`Systemd.inventory/1` is bounded/read-only. The store locks cover reconciliation, launch, custody and reclaim. `Lifecycle.authority_lost/1` prevents further reclamation by that custodian; a pending manager command remains fenced by its marker. `Snakepit.Local.dev_store/1` constructs an explicit supported-provider configuration only. Portable development guests are launched by an external tool and attached. A process-group cleanup result cannot fulfill the owned-provider positive cgroup guarantee. Systemd user-manager support is conditional on equivalent proof, not an automatic fallback.

Sources: `snake20261127.zip::snakepit_bridge_slop_report/snakepit/03-otp-state.md`; `snake20261127.zip::snakepit_bridge_slop_report/snakepit/06-findings.md`; `0210_distributed_architecture_reset.md`; `0220_mix_composition_and_rebuild_spec.md`. The provider's module documentation/tests contain its exact command and evidence contract; see official [systemd.service](https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html), [systemd.kill](https://www.freedesktop.org/software/systemd/man/latest/systemd.kill.html), and [kernel cgroup v2](https://docs.kernel.org/admin-guide/cgroup-v2.html) for the underlying facilities.

See [foundation refinement](foundations.md) for operation-bound admission, resource-domain fences and optional profile boundaries. Earlier worker descriptions are specific to the worker profile.
