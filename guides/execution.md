# Invocation, scoped resources, and settlement

Snakepit supports two consumer tiers over the same core contracts:

1. **Copied-value invoke-only callers:** Pass and return validated PG3 values (integers, floats, UTF-8 strings, raw `Snakepit.Core.Value.Bytes`, lists, and maps) with no implicit scope, pool, or process registry required.
2. **Scoped foreign-resource callers:** Explicitly open resource scopes (`open_scope`), hold typed handles to guest-resident objects, pass handles across borrowing or consuming operations, and release them deterministically (`release`, `close_scope`).

## Final admission checks

For persistent guests, `Worker.Guest` or `Worker.Endpoint` owns the final decision to dispatch. The applicable checks include

- A catalog-bound call matches its reviewed operation ID and interface hash. Dynamic calls require the configured access policy.
- Caller principal and host-local `Requirements` satisfy the policy for this specific request (grants are single-attempt decisions, never transferable tokens).
- The 7-field authority fence matches the active workload incarnation.
- Every supplied handle belongs to the current immutable resource domain and has not been consumed or closed.
- Encoded payload sizes fit negotiated wire budgets, the calling process is still alive, the original monotonic deadline has remaining budget, and the serial execution lane is free.

## Settlement outcomes and quarantine rules

| Outcome | Evidence required | Post-call domain state |
| --- | --- | --- |
| `:rejected` | Positive nondispatch evidence (refused locally in admission or returned as trusted SDK `Refused` before effectful foreign work began). | This attempt did not run. Check the refusal before reusing the session or its handles. |
| `:completed` | The guest reports completion, including a possible structured `foreign_error`. | Inspect result validity and resource safety separately. A valid copied result can survive quarantine. A consumed handle is stale. |
| `:unknown` | Delivery or completion became uncertain after possible dispatch (carrier drop, deadline expiry, or controller crash). | Automatic replay is forbidden. Uncertain resource mutations quarantine the domain so a reconnect cannot silently reuse corrupted state. |

### Reference publication handshake

When an operation creates a scope or returns a new foreign handle, Snakepit requires a bounded caller acknowledgment before freeing the serial lane for subsequent traffic. A scope or handle belongs to its original resource domain. A release batch accepts at most 32 distinct handles. The default limits are 32 live handles and one scope. A handler can advertise limits up to 1,024 live handles and 4,096 scopes. The negotiated session limits govern each call.

## Stateless one-shot CLI profile (`Snakepit.Sub.CLI`)

Not every native tool speaks persistent PG3 frames. `Snakepit.Sub.CLI` applies Snakepit's pure admission and codec budgets to a single `Sub.run/3` or `SubRemote.run/5` invocation:

- No `Hello` handshake, persistent guest loop, or scoped handles are allocated.
- Admission validates arguments and budgets before launching the fixed, pre-approved executable with the selected containment (`:root` or `:group` on Linux, `:strong` on Windows).
- Program exit status, complete captured output within byte caps, and confirmed native cleanup are verified independently; uncertain OS cleanup never settles as a clean collection.
