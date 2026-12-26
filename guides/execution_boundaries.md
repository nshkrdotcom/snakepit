# Execution boundaries and ownership

[Cross-repository decisions](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/boundaries.md) · [Direct contracts](contract_development.md)

## Who can change each fact?

| Fact | Owner | Limit |
|---|---|---|
| Valid request, supported callback group, requirements and outcome | Pure Core functions over supplied values | The host loads the selected module and supplies its exports. Structural support grants no rights. |
| Current deployment, grant and permission to dispatch | Host policy and the selected authority | For workers the endpoint performs final checks in one turn. Remote policy work must finish outside this turn. |
| Session protocol state | One binding driver per session | Pass bytes, elapsed time, credits and loss to the engine. Bound reads, writes and pending bytes. Never let user work block revocation. |
| Causal settlement | `Attempt.step/2` | Evidence of nondispatch permits rejection. Ambiguous loss after dispatch quarantines the worker. |
| Worker execution slot | Endpoint | Serial Direct admits one active call and rejects contention. A pool reservation cannot overrule it. |
| Physical cleanup | Sub owner or selected custody provider | Keep unresolved cleanup charged. A cancelled task, reply timeout or disconnected socket cannot certify death. |

The worker's private `Admitted` value carries the approved request, action, fence and local deadline to the binding task. Warmup uses the same checks. The owner-loss cleanup queue may only close its own resources. Preserve the authorized request as the local record. The outgoing budget may decrease to account for time spent locally. Changes to any other request input require new admission. Never reuse an admission across a receive, a reconnect or a different attempt.

## Extension surface

The application supplies explicit supervision and policy. Choose a provider and any optional host services. Depend on public operation and outcome data, `Executor.invoke/3` and the optional callback groups a consumer actually uses. Binding authors own their own wire schema. Endpoint state, admission decisions, protocol engine types, process identifiers and reservation records remain internal. No required callback for streams, pools or native tasks is added to the unary interface.

Core has no package dependencies. The worker and optional pool each consume
Core. Keep Sub, gRPC, VM inspection, time and process effects outside Core's
semantic modules. The internal Inbox module is explicitly impure shared OTP
infrastructure for bounded admission, owned in the same package without changing
those semantic boundaries. The optional `Protocol` behaviour describes deterministic transitions
for new drivers. The future gRPC extension owns its separate framing. Admission, session
transport and OS cleanup remain separate.

`ExecutionLane` and `TransferSpec` record future requirements only. One owner must observe task failure, coordinate native and BEAM concurrency budgets, reject unsafe reentry and release dependent resources before their parent. Do not wait on a lock while calling foreign code. Report bounded identifiers, status and reason codes by default. Keep payloads, credentials and handles out of diagnostics.
