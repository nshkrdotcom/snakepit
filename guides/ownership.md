# Ownership, debt and reclamation

Owned Guest custody starts from one acquisition. Its host retains provider identity, canonical custody record, full original observations and the application session pinned to that process. Attached Endpoint custody is external; closing its conversation is not authority to terminate the service process.

Endpoint retains its current domain and at most one prior unresolved domain. Installing a second domain preserves old obligations and allows independent safe copied work on the current domain. A third domain is refused until sufficient evidence releases the exact old obligation. There is no debt store-transfer or export escape.

## Explicit old-domain reclamation

`Snakepit.Worker.Endpoint.reconcile_cleanup(endpoint, original_fence, evidence)` accepts a bounded evidence map through a separate single control inlet. The host must install `cleanup_verifier: fn original, evidence, current_principal -> ... end` and may set `cleanup_verification_ms` from 1 through 8000. The verifier runs outside Endpoint. It must authenticate the current caller's right to release that retained original obligation and verify the exact provider, full original fence, domain, connection and pinned release predicate. Return `:complete` only for sufficient original evidence; every other result retains debt.

No verifier is installed by default. Wrong principal/fence, a changed obligation, a timeout, an arbitrary directory replacement or an incomplete receipt cannot release debt. The owner normalizes callback output before delivery and waits for actual verifier DOWN. Caller timeout or death keeps the task and inlet charged. A late sufficient receipt can release only matching old debt; it cannot reopen caller outcomes or clear uncertainty about external effects.

Both preparation workers and cleanup workers retain their capacity until actual termination. Guest also defers its final Pool disposition if native cleanup completes while a preparation callback remains outstanding. Source-level bounds and the full native/platform qualification remain separate obligations.

Successor recovery is cleanup-only. Retain the original cleanup tools and receipts while their live obligations exist. Quarantine means named admission/resource exclusion, not a statement that an old process has ceased.
