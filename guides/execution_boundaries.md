# Effect boundaries and authority

| Fact | Owner | Required boundary |
| --- | --- | --- |
| Reviewed dispatch and exact principal grant | Host authority | Before foreign effects; revalidate after asynchronous preparation. |
| Caller settlement and most recent execution knowledge | Guest or Endpoint | Preserve original deadline and immutable caller result. |
| Delivery sequence and authenticated session | Guest or Binding.Guest.Session | Strict once-per-delivery; no ambiguous replay. |
| Foreign references and provisional result | Language binding handler | Bounded stage, encode, grant recheck, one commit or abort. |
| Native cessation and original cleanup evidence | Selected custody provider | Exact acquired native identity; timeout is insufficient. |
| Physical scheduling debt | Original owner and Pool/Runtime composition | Release only on the pinned sufficient evidence. |

Core definitions are pure and must not import libraries, perform dynamic lookup or execute user code. The SDK's `Refused` signal is trusted proof that no effectful foreign work began. Import, lookup or invocation after an effect cannot be relabelled rejection because an exception occurred.

One private Windows synchronous-pipe worker owns the original thread, handles, buffer and cancellation generation. Cancellation acceptance and a deadline do not release it. Actual completion and join are distinct required cuts. Linux descriptor normalization and protected one-shot bootstrap belong to Sub; application protocol and grant authority belong to Pit.

The SDK process permit is a trusted runtime boundary, not isolation against hostile Python/Rust code. PID is checked before inherited locks. Repeated serving, forked inherited serving and application adoption are refused. A legitimate external owner can still retain a process after guest admission retires; Endpoint has no implicit kill right.
