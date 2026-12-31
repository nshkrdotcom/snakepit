# Execution foundation contracts

Guest semantic protocol is 4. PG3 framing/value codec remains version 3. Public SDK and Hex versions, native artifact versions, binding ABI, manifest schema, semantic interface identity and runtime incarnation are independent boundaries; equality at one boundary never substitutes for another.

A request has a logical request ID, a fresh attempt ID, a remaining budget and an explicit operation. One conversation assigns a strictly increasing delivery sequence without wraparound. Session, workload incarnation and authority epoch remain distinct. The application fence contains exactly `worker_id`, `authority_id`, `authority_epoch`, `domain_epoch`, `session_id`, `incarnation_id` and `custody_ref`; `domain_epoch` equals the actual workload incarnation.

An operation reference contains `operation_id` and `interface_hash`. Host review supplies the concrete Catalog definition and binding. The wire does not carry host-local Requirements or create authority from a principal claim. A supported direct or constrained service profile needs installed host policy; constrained services accept copied `app.*` operations without scopes or handles.

A custody commitment uses the existing private generic PG3 payload encoder over a provider record of at most 4096 encoded bytes. Its domain-separated digest includes the payload length. The host retains full original evidence. SDKs do not import Sub or infer process control from a provider name.

The default linked resource profile has 32 live handles and one scope. Rich reflection permits 1024 live handles and 4096 scopes, within negotiated aggregate wire/value budgets. Release batches contain at most 32 unique handles. Namespace-specific linked i64/u64 conversion is separate from neutral bounded bigint values.

The caller result is immutable. A correlated copied terminal can refine one retained current/recent metadata record from unknown to completed, once. It cannot publish a late reference, reopen a result or free physical cleanup debt. Invalid conflicting terminals remain faults.
