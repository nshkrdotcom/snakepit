# Execution choices and settlement

## One invocation, several selectors

A request contains a neutral operation, request/attempt IDs, remaining budget, trace, and an optional scope. It is sent to a `Core.Target` through an injected `Core.Executor`. Generated and dynamic Bridge calls share this boundary.

Only invoke/3 is required. A backend target can dispatch an approved local operation or call an external service directly. The backend admits the request against trusted facts, including any interface and environment constraints. Resource support requires the complete open_scope/3, close_scope/3 and release/4 group. Eligibility is a separate extension. The service port belongs to the managed endpoint and pool profile. Neither resource support nor eligibility follows from transport choice.

A direct worker target resolves an endpoint immediately. There is no implicit resource-scope allocation, pool, discovery scan, or scheduler for a copied-value call. The endpoint still serializes access to its guest incarnation: “direct” means bypassing pool selection, not bypassing ownership and safety checks. Serialization-free embedded execution is a separate executor with different crash semantics and is not implemented by the gRPC profile.

Several explicit endpoints use the same direct API. The host selects a target using its own actor, partitioning rule, or orchestration. A pool is not needed to make endpoints independently supervisable.

A pool target selects from its configured worker targets. `max_active`, `max_queue`, and pure `policy` belong to that pool instance. `implementation` selects a different pool service at composition time. The initial pool uses round robin among members not reserved by that coordinator. An implementation replacement must satisfy `Core.Service`; a different selection policy satisfies `Pool.Policy`. Neither replacement changes Bridge lowering or the binding.

## Final admission belongs to the endpoint

An endpoint accepts one operation at a time and has no hidden direct-call queue. Busy, invalid ownership, stale reference, expired budget, invalid value, and unavailable capability are pre-dispatch refusals when they can be established before handing control to the binding.

Pool selection is tentative. For a fixed local member, the coordinator requests a single-use reservation on the endpoint's own gate. If a member refuses that reservation before dispatch, the pool can select another eligible member for an unscoped call. Once the caller has a reservation there is no automatic retry. A scope remains on its original incarnation.

Checkout keeps the payload with the caller. At most `max_active + max_queue` offers of at most 32 KiB each may await notification processing per coordinator. The model separately bounds accepted and queued jobs. The deadline covers both waits. First-admissible selection lets work for an idle member proceed when another worker has scoped work queued. Expiry removes the queued entry. A coordinator timeout, checkin or loss of the caller cannot prove physical cleanup. Hosts must separately limit network ingress and protect the local VM from arbitrary senders.

## Scopes are endpoint-owned

A copied result needs no scope. A live guest object needs an explicit scope opened by an owner process. The scope contains authority/epoch, resource domain/epoch, scope/owner identity and generation. In the worker profile the domain maps the real worker/incarnation. A pool derives affinity from those fields and its member list. It does not maintain a second authoritative affinity table.

The original owner PID is carried as trusted **local execution metadata**, outside Request/Target/Trace/wire data. The original caller submits through its selected endpoint after checkout. The endpoint monitors that owner. Passing a handle/context to another PID transfers no authority. The initial same-node implementation trusts its own application code; `caller:` is not an authentication boundary against malicious code running in the BEAM.

Pool provenance in `Scope.pool` is informational. Restarting a pool drops its queued work and reservations but does not invalidate endpoint scopes. A scope can remain valid while temporarily unroutable because its endpoint is unavailable or removed from membership. Validity and reachability are different facts.

## Settlement contract

| Outcome | Evidence | What it does not promise |
|---|---|---|
| `rejected` | The operation was not dispatched for execution. | Another attempt with the same application intent was never made. |
| `completed` | A matching terminal value or guest exception arrived. | External side effects can be rolled back, or returned handles remain alive forever. |
| `unknown` | Execution may have occurred and the caller cannot establish the result. | That a worker was killed, that capacity was reclaimed, or that retry is safe. |

The endpoint records possible dispatch before starting the effect. A binding can return stronger `:not_dispatched` evidence, but an arbitrary timeout/exception cannot. Request ID, attempt ID, and trace are retained on all three outcomes. Late/duplicate responses cannot produce a second settlement or turn an already returned `unknown` into a success.

A pool may disappear after submitting to an endpoint. The endpoint can finish the attempt although the original caller receives `unknown` from the lost authority. The pool cannot reconstruct a response it never observed. Scope survival therefore does not imply durable result storage.

## Cancellation and resource release

A caller death or deadline before dispatch removes pending work. After possible dispatch, stopping a BEAM task or cancelling an RPC does not establish guest cessation. The endpoint quarantines uncertain execution. Owned policy additionally requests reclamation; attached policy closes/quarantines the session and requires a new incarnation or a separately designed quiescence capability. The initial implementation does not implement quiescent same-incarnation resumption.

`open_scope` publishes a descriptor only after confirmed creation. Possible creation without a validated descriptor returns `:scope_open_unknown` with request/attempt/trace correlation; no handle is fabricated. `close_scope` and `release` use the same dispatch and outcome rules as invocation. A close is not acknowledged merely because local bookkeeping was deleted. Guest cleanup can run user finalizers, fail, or hang; failure leaves a bounded ownership obligation and uncertain execution rather than a fabricated “released” result.

A durable job service, with stored acceptance/progress/results and resubmission semantics, is a different completion contract. A synchronous invocation or a local task handle does not implement it. The separate local job prototype demonstrates the proposed storage model under review.


## Eligibility, safe reselection and drain

`Endpoint.describe/1` gives a point-in-time description. `subscribe/2` returns token, source PID and initial structural snapshot; `unsubscribe/2` removes it. The Executor resolves targets with explicit local options and provides optional corresponding observation callbacks. Snapshots carry authority, epoch, worker, incarnation, session and observed sequence; the pool monitors the source and resubscribes when absent/replaced. Structural notifications do not broadcast transient busy changes. Requirements are bounded neutral conjunctions (including optional approved worker/session fences), not remote authorization. Pool filters candidates; Endpoint checks suitability and negotiated namespace support atomically before dispatch. Existing custom executors can omit observation ports for direct execution or no-requirement pool selection.

Only unscoped invocation with a matching proven pre-dispatch rejection in the bounded retryable vocabulary may reselect an untried member within the original deadline. Scope creation, scoped calls, completed and unknown outcomes never reselect. A pool may exclude a member from new selection without removing scope cleanup routing (`Pool.exclude_member/2`). `Endpoint.drain/2` refuses new scope/unscoped admission; `:wait` permits existing scoped work and cleanup, `:close_scopes` initiates closure, `:invalidate` disruptively revokes local access. A drain deadline does not establish guest cessation or containment reclamation.

A healthy pre-dispatch close rejection preserves a live scope. Post-dispatch cleanup failure or uncertainty quarantines the incarnation. Session loss invalidates local access and reports bounded unresolved cleanup rather than inventing a remote cleanup acknowledgement.

Sources: `0210_distributed_architecture_reset.md`; `snake20261128.zip::snake/historical_designs/03_snakepit_decomposition/snakepit_rearch/03_pool_layer.md`; `snake20261128.zip::snake/historical_designs/01_snakepit_next_gen/new_snakepit_arch/06_worker_job_queue_mode.md`; `snake20261127.zip::snakepit_bridge_slop_report/snakepit/06-findings.md`.

## Final deployment check

For generated calls Invocation.ref identifies the actual operation/interface pair; Requirements contains only constraints. A consumer can require isolation: :external. Requirements.satisfied? filters advertised facts. The executor still checks availability, resource affinity and current authorization. Admission.check(request, authority, access, evidence, grant) compares the exact actual request, current authority and trusted deployment evidence. The host grant is local policy and the backend still verifies dispatch correspondence. An external isolation requirement refuses embedded execution even for the same interface. A remote service needs only authority_id and authority_epoch. A worker uses its full fence.

Pass admission_policy: fn request, fence, access -> {:ok, evidence, grant} end when configuring a worker for generated or isolation-constrained requests. The policy must use current local evidence and validate the operation against its approved route. It must be bounded, with no network or blocking work in the endpoint. Missing permission rejects before dispatch. The callback and grants stay local. Existing scope cleanup remains fenced during revocation. Raw calls retain their selected trust profile. Custom executors own equivalent enforcement.

See [foundation refinement](foundations.md) for operation-bound admission, resource-domain fences and optional profile boundaries. Earlier worker descriptions are specific to the worker profile.

## Local submission and physical capacity

An attached Endpoint admits one pending work envelope through a shared cell before the mailbox. Invocation and scope or handle operations compete for that cell. Saturation rejects with `:busy`. The original budget includes admission time. Losing the reply after submission leaves execution uncertain. Control operations and publication confirmation remain independent.

A fixed Pool selects only from the members supplied at startup. It excludes lost members and reports unresolved grants through `Pool.status(pool).unresolved` for the lifetime of the coordinator. Its `max_active` bounds logical calls. The host provisions replacements and must account for unresolved custody using the original provider's evidence, including across Pool restarts. A fresh coordinator cannot certify that a previous workload stopped.
