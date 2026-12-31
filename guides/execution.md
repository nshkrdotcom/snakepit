# Invocation, resources and settlement

The host chooses a target and executor. Copied calls need no implicit scope, pool or registry. Resource operations are optional as a group; an invoke-only implementation remains a supported Core consumer.

Final admission verifies the reviewed operation/interface pair, principal, exact installed binding, current authority fence, host-local Requirements, resource ownership, value budgets, live caller, original deadline and reserved lane. The policy result is an exact decision for that request and access; it is not a transferable capability. Both owned Guest and attached Endpoint use this law, including resource scope creation. Cleanup follows the original owner and identity even if later placement requirements change.

## Outcomes

| State | Evidence |
| --- | --- |
| `rejected` | The attempt did not enter dispatch. |
| `completed` | A matching terminal was assessed against the original definition. A foreign error is still completion. |
| `unknown` | Execution may have occurred; automatic replay is forbidden. |

Result validity and resource safety are independent. Known copied completion survives subsequent transport loss. Invalid results and uncertain resource publication quarantine the affected domain. A caller's timeout cannot prove that a foreign call or native operation stopped.

Scope creation and reference publication use a bounded acknowledgement from the original caller before the lane is reusable. Scope IDs and handles carry the original immutable resource domain. Stale, forged, duplicate or mixed-domain releases fail before mutation. A healthy original conversation can be reused; a quarantined domain cannot be reset by reconnecting its SDK.

The CLI backend is a separate one-shot copied profile. `Snakepit.Sub.CLI` admits before one `Sub.run/3` or `SubRemote.run/5` acquisition. It has no Hello, scope or reusable guest state. The codec chooses bounded arguments and decodes program output, but cannot replace the installed executable or containment. Program exit, complete captured output and exact native cleanup are checked separately; uncertain cleanup never becomes a successful collection.
