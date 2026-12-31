# Ownership, debt and reclamation

Owned Guest custody starts from one acquisition. Its host retains provider identity, canonical custody record, full original observations and the application session pinned to that process. Attached Endpoint custody is external; closing its conversation is not authority to terminate the service process.

Endpoint retains its current domain and at most one prior unresolved domain. Installing a second domain preserves old obligations and allows independent safe copied work on the current domain. A third domain is refused until sufficient evidence releases the exact old obligation. There is no debt store-transfer or export escape.

## Explicit old-domain reclamation

`Snakepit.Worker.Endpoint.reconcile_cleanup(endpoint, original_fence, evidence)` accepts a bounded evidence map through a separate single control inlet. The host must install `cleanup_verifier: fn original, evidence, current_principal -> ... end` and may set `cleanup_verification_ms` from 1 through 8000. The verifier runs outside Endpoint. It must authenticate the current caller's right to release that retained original obligation and verify the exact provider, full original fence, domain, connection and pinned release predicate. Return `:complete` only for sufficient original evidence; every other result retains debt.

No verifier is installed by default. Wrong principal/fence, a changed obligation, a timeout, an arbitrary directory replacement or an incomplete receipt cannot release debt. The owner normalizes callback output before delivery and waits for actual verifier DOWN. Caller timeout or death keeps the task and inlet charged. A late sufficient receipt can release only matching old debt; it cannot reopen caller outcomes or clear uncertainty about external effects.

Both preparation workers and cleanup workers retain their capacity until actual termination. Guest also defers its final Pool disposition if native cleanup completes while a preparation callback remains outstanding. Source-level bounds and the full native/platform qualification remain separate obligations.

For `Binding.Guest`, the host-prepared connection owner holds at most two original Sessions, including live, retiring and unresolved entries. It registers each Session before activation and survives Endpoint and task-supervisor death. A close callback returning or raising cannot release its original carrier before the concrete resource has actually terminated. After Hello may have entered a foreign factory, socket disposal alone also cannot release the application obligation. Sufficient original evidence follows Endpoint's existing reconciliation path; this owner adds no cleanup store or evidence-transfer route.

Retain `Endpoint.prepare_options/1` and `Runtime.prepare_options/1` results in the original supervising host. Their child specifications do this automatically. Passing the exact preparation to a later caller preserves its admission owner; a dead owner refuses. A fresh caller without that original value cannot establish continuity by reusing display names. Replacing the whole stable host still requires the original external cleanup or enforced admission exclusion.

The local native helper's original Port is retained during PREP failure and stop. Failed command delivery, an expired readiness budget, Port DOWN or a malformed callback result is not an observed child exit. The preparation stack waits for the original exit status and Port disposal. An exception before an acquisition receipt leaves an unresolved carrier charge; later unrelated DOWN messages do not manufacture a receipt.

Successor recovery is cleanup-only. Retain the original cleanup tools and receipts while their live obligations exist. Quarantine means named admission/resource exclusion, not a statement that an old process has ceased.
