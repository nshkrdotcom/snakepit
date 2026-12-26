# Execution foundation contracts

See the coordinated [architecture docset](https://github.com/nshkrdotcom/docs/tree/main/snake-v2-architecture). Implemented serial guests and attached endpoints coexist with explicit contracts for additional profiles. A declared shape or callback does not establish runtime support or release qualification.

| Area | Source contract | Deferred |
|---|---|---|
| Operation identity | `Core.OperationRef`, `Invocation.ref`; no second contract in Requirements; exact pair membership | Backend-specific dispatch proof for additional profiles |
| Admission | `Admission.check(request, authority, access, evidence, grant)` compares exact request; Endpoint `admission_mode` and actual-request policy | Authenticated new backend qualification |
| Resources | Neutral Scope/Handle domain ID and epoch; `Worker.ResourceDomain` maps worker incarnation; the serial Guest owns one scope and up to 32 buffer handles | Additional native resource kinds, multiple domains, transfer |
| Requirements | `Requirements.combine/2` conjoins exact/nested hard requirements and fence intersections | Profile-specific quantitative capacity/affinity and reservation algorithms |
| Value and profiles | `Core.DataPlane` and `ExecutionProfile` proposed shapes, no runtime implementation | Native-local tokens, bulk transfer, stream and durable contracts |
| Future durable prototype | Schema 4, trusted dynamic only; referenced work rejects | Contract-bound durable acceptance and dispatch approval |
| Distribution | Canonical library apps, explicit optional dependencies | Detached release and external registry qualification remain separate gates |

For dynamic authorization a trusted host configures `admission_mode: :contract_bound` with a policy accepting the actual request, authority and attested access and returning trusted evidence and a grant. Contract-bound is the default. Development reflection requires explicit `:trusted_dynamic` selection. A caller cannot switch modes by dropping its ref. Referenced requests and isolation requirements need grants even in the dynamic profile. A grant is not a credential or dispatch proof: the backend must bind the actual namespace/name/payload/receiver to the approved operation, verify ownership and reserve capacity before effects. Cleanup is a separate scoped action. Pool availability is advisory; the selected backend owns final admission. `Requirements.combine/2` is a limited pure conjunction, not a scheduler.

Scope and Handle are portable descriptors with `domain_id` and `domain_epoch`. The worker mapping uses real worker/incarnation IDs; transport fences continue using those fields. `Core.Value` is bounded copied control-plane data plus inert references. `LocalResource` is intentionally not a portable Value. No implicit copies or migration.

The future standalone gRPC extension uses `snakepit.body/3` inside protobuf frame protocol 1.
Owned serial guests use the separate bounded `Frame` protocol 2 with contiguous
raw byte slices. Both operation projections include explicit `ref`, null or the
exact operation/interface pair. No migration is provided for older greenfield
bodies or job schemas. Host grants and requirements never travel as credentials.
The [verification guide](verification.md) identifies the actual owning test and
runtime gates; deferred profiles remain explicit refusals.

Reviewed static Python and Rust calls, approved definitions, and scoped buffer
operations are implemented and exercised by the generated Bridge consumer.
Trusted dynamic reflection remains a separately selected authorization profile.
Generated General and Surface receiver and rich lowering remain deferred with
their independent authorization requirements. Test policies are not production
authorization, and an executable
fixture is not evidence that its target-specific qualification has run.

## Admission invariants

Warmup can run arbitrary foreign code and uses the ordinary operation checks, including on reconnect. Opening a scope uses a distinct control action and the configured policy. Only authenticated scope cleanup bypasses ordinary revocation. A policy needing a remote lookup must arrange fresh local evidence before admission.

Host Evidence has an independent set of exact pairs and trusted capability, label, profile and environment facts. A grant binds the final request after routing and budget reduction. Do not construct evidence by copying the request. The endpoint checks declared suitability for routing, then checks trusted facts during admission when a grant is required. The backend owns the last check against the actual dispatch table. A missing fact cannot satisfy a hard requirement. A grant must never become a durable job credential.

A resource domain is an authority-scoped lifetime, independent of a scheduling slot. In the worker profile domain ID equals worker ID and domain epoch equals incarnation ID. The worker pool may route only that mapping. A future multi-domain pool needs an explicit domain resolver before admitting such references.

## Supported and declared boundaries

The [cross-repository contracts](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/foundation-freeze.md) define the initial targets. The table distinguishes implemented serial boundaries from declared future profiles. No support claim follows solely from the presence of callbacks or fixtures.

| Boundary | Owner and contract |
|---|---|
| Direct operations | `Executor.invoke/3` stays minimal. One-shot, embedded and external backends can keep native mechanisms. |
| Linked | Worker.Guest owns the admission and publication lane. The custody adapter owns the bound Sub state; the endpoint passes serial frames through stdio or qualified local IPC. |
| Attached serial | `Core.Service`, `Core.Binding`, `Worker.Endpoint`, the task-based Pool shell and `snakepit_channel.proto` model bounded serial operation. |
| Concurrent | `Core.Session` implements negotiation and a finite credit/cancellation/quiescence transition model. `Core.Session.Service`, `Core.Session.Binding` and `snakepit_session.proto` declare the async boundary. `Worker.SessionEndpoint`, `Pool.Session` and `GRPC.SessionBinding` explicitly refuse unimplemented execution; a live driver and generated session stubs are not supplied. |
| Admission | After verified installation a dedicated VM-bound Sub Direct guest can use `Admission.local/4` for unscoped generated copied calls. No caller-supplied approval. Recheck fence, exact definition, constraints and settlement. Shared, attached, delegated and scoped work needs host authorization. |
| Policy | Serial snapshot callbacks are bounded pure functions. Dynamic lookups use `Admission.Policy` outside serialized control, rechecking the pending decision, owner, fence, deadline and reservation before dispatch. |
| Continuity | `session_profile: :serial` and `continuity: :pinned` are defaults. `:multiplex` and `:stateless` select independent deferred worker capabilities. Resolve and pin only fresh attempts after authenticated readiness. No replay or resource migration. |
| Custody | Quarantine unresolved slots or the entire ambiguous store. Preserve markers and the independent inventory. Unrelated workers remain available. |
| Distribution | Each reusable library owns one package. Bridge owns schema and native lowering. Pit sees only bounded semantic values, references and approved definitions. |

The negotiated lane ceiling is structural. Only the authority can grant a current reservation. Credit requires items and bytes. Bound pending frames and attachment assembly separately from the control reserve. Keep capacity charged after cancellation until quiescence or proven isolation. Reject late epochs. Confirm resources by one-use delivery token.
