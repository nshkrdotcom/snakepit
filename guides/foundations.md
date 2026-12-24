# RFC 002 foundation refinement (D-17–D-26)

See the coordinated [architecture docset](https://github.com/nshkrdotcom/docs/tree/main/snake-v2-architecture), `20261219/foundations.md`. The code here remains a greenfield skeleton; no release qualification follows from these shapes.

| Area | Source contract | Deferred |
|---|---|---|
| Operation identity | `Core.OperationRef`, `Invocation.ref`; no second contract in Requirements; exact pair membership | Backend-specific dispatch proof for additional profiles |
| Admission | `Admission.check(request, authority, access, evidence, grant)` compares exact request; Endpoint `admission_mode` and actual-request policy | Authenticated new backend qualification |
| Resources | Neutral Scope/Handle domain ID and epoch; `Worker.ResourceDomain` maps worker incarnation; single scope | Typed native resources, multiple domains, transfer |
| Requirements | `Requirements.combine/2` conjoins exact/nested hard requirements and fence intersections | Profile-specific quantitative capacity/affinity and reservation algorithms |
| Value and profiles | `Core.DataPlane` and `ExecutionProfile` proposed shapes, no runtime implementation | Native-local tokens, bulk transfer, stream and durable contracts |
| Durable prototype | Schema 4, trusted dynamic only; referenced work rejects | Contract-bound durable acceptance and dispatch approval |
| Distribution | Canonical library apps | Mixed-root release qualification pending |

For dynamic authorization a trusted host configures `admission_mode: :contract_bound` with a policy accepting the actual request, authority and attested access and returning trusted evidence and a grant. Contract-bound is the default. Development reflection requires explicit `:trusted_dynamic` selection. A caller cannot switch modes by dropping its ref. Referenced requests and isolation requirements need grants even in the dynamic profile. A grant is not a credential or dispatch proof: the backend must bind the actual namespace/name/payload/receiver to the approved operation, verify ownership and reserve capacity before effects. Cleanup is a separate scoped action. Pool availability is advisory; the selected backend owns final admission. `Requirements.combine/2` is a limited pure conjunction, not a scheduler.

Scope and Handle are portable descriptors with `domain_id` and `domain_epoch`. The worker mapping uses real worker/incarnation IDs; transport fences continue using those fields. `Core.Value` is bounded copied control-plane data plus inert references. `LocalResource` is intentionally not a portable Value. No implicit copies or migration.

Serial wire body is `snakepit.body/3`; frame protocol 1 unchanged. Operation includes explicit `ref` null or exact pair. Old greenfield bodies and job schemas refuse; no migration. Host grants and requirements never travel as credentials. No build, test or runtime qualification was performed; deferred profiles must remain explicit refusals. Existing worker resource and custody obligations remain unchanged. See [verification](verification.md).

Existing executable consumer fixtures are not a verification result. Some positive generated-Python and receiver scenarios now require the deferred approved export-table and receiver profiles; retain these as blocked acceptance obligations rather than treating a skipped or refused call as success. The model policies in fixtures are not production authorization.

## Admission invariants

Warmup can run arbitrary foreign code and uses the ordinary operation checks, including on reconnect. Opening a scope uses a distinct control action and the configured policy. Only authenticated scope cleanup bypasses ordinary revocation. A policy needing a remote lookup must arrange fresh local evidence before admission.

Host Evidence has an independent set of exact pairs and trusted capability, label, profile and environment facts. A grant binds the final request after routing and budget reduction. Do not construct evidence by copying the request. The endpoint checks declared suitability for routing, then checks trusted facts during admission when a grant is required. The backend owns the last check against the actual dispatch table. A missing fact cannot satisfy a hard requirement. A grant must never become a durable job credential.

A resource domain is an authority-scoped lifetime, independent of a scheduling slot. In the worker profile domain ID equals worker ID and domain epoch equals incarnation ID. The worker pool may route only that mapping. A future multi-domain pool needs an explicit domain resolver before admitting such references.

## Foundation freeze · D-43–49

The [cross-repository contracts](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/foundation-freeze.md) define the initial targets. These modules are skeletons. No support claims follow from the presence of callbacks or fixtures.

| Boundary | Owner and contract |
|---|---|
| Direct operations | `Executor.invoke/3` stays minimal. One-shot, embedded and external backends can keep native mechanisms. |
| Linked | Worker.Guest owns the admission and publication lane. The custody adapter owns the bound Sub state; the endpoint passes serial frames through stdio or qualified local IPC. |
| Attached serial | `Core.Service`, `Core.Binding`, `Worker.Endpoint`, the task-based Pool shell and `snakepit_channel.proto` model bounded serial operation. |
| Concurrent | `Core.Session.Service` and `Core.Session.Binding` carry asynchronous commands. `Worker.SessionEndpoint` and `Pool.Session` track independent exchanges. `snakepit_session.proto` defines the gRPC mapping. Driver, reducer and generated stubs are pending. |
| Admission | After verified installation a dedicated VM-bound Sub Direct guest can use `Admission.local/4` for unscoped generated copied calls. No caller-supplied approval. Recheck fence, exact definition, constraints and settlement. Shared, attached, delegated and scoped work needs host authorization. |
| Policy | Serial snapshot callbacks are bounded pure functions. Dynamic lookups use `Admission.Policy` outside serialized control, rechecking the pending decision, owner, fence, deadline and reservation before dispatch. |
| Continuity | `session_profile: :serial` and `continuity: :pinned` are defaults. `:multiplex` and `:stateless` select independent deferred worker capabilities. Resolve and pin only fresh attempts after authenticated readiness. No replay or resource migration. |
| Custody | Quarantine unresolved slots or the entire ambiguous store. Preserve markers and the independent inventory. Unrelated workers remain available. |
| Distribution | Each reusable library owns one package. Bridge owns schema and native lowering. Pit sees only bounded semantic values, references and approved definitions. |

The negotiated lane ceiling is structural. Only the authority can grant a current reservation. Credit requires items and bytes. Bound pending frames and attachment assembly separately from the control reserve. Keep capacity charged after cancellation until quiescence or proven isolation. Reject late epochs. Confirm resources by one-use delivery token.
