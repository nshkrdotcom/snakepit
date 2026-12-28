# Snakepit Core

Development contract for both linked and Independent clients. Separate a completed foreign error from a rejected call, an uncertain attempt and custody cleanup. See [consumer acceptance](../../guides/contract_development.md).

This project contains portable execution data, value validation and encoding,
and deterministic attempt settlement. It has no dependencies or application
callback and starts no processes on application loading. Its semantic modules
do not read clocks, generate identity, resolve targets, launch workloads or
contact guests. `Snakepit.Inbox` is separate, explicitly impure OTP
infrastructure: callers install bounded ETS cells and one-use aliases for
pre-mailbox admission. Standalone Pool shares it without depending on Worker.

`Target` identifies selection authority, not a local GenServer. Its optional
`node` field defaults to `:local`; a binary label can identify future authority
placement. A guest's gRPC address is independent binding configuration.

`Executor` requires only invoke/3. An explicit backend can settle a copied operation without a process, scope, transport or service. Resource control and eligibility are optional callback groups. Binding belongs to the persistent guest profile.
`Request` contains a remaining duration and end-to-end identity. `Attempt.step/2`
distinguishes proved nondispatch from uncertain execution and ignores late
settlements. It makes no worker-retirement or physical-capacity decision.

`Executor.check/2` consumes exported function pairs collected by the host.
`Protocol.step/2` describes a driver-independent session engine. It is an
internal design contract for new bindings. It grants no execution authority.
See [execution boundaries](../../guides/execution_boundaries.md).

`Scope` and `Handle` fence authority epoch, resource domain epoch and owner identity.
Owner IDs preserve the supplied 1..256-byte UTF-8 semantic label; exact equality
and the original monitored owner control use. Epochs and serial resource IDs
retain their separate nonzero random identity requirements.
Pool metadata is provenance. The endpoint remains resource authority, so a pool
coordinator need not reconstruct another live-reference registry after restart.

`Value` preserves arbitrary precision integers, explicit bytes, namespaced guest
extensions and nested handles. User maps have binary keys and are always tagged
as data. Python dictionaries with other key types use a Bridge extension. Default
bounds are depth 32, 10,000 nodes and 1 MiB of value data; transport framing has its
own bound. No wire string is turned into an atom.

Run `mix test --warnings-as-errors --seed 41` from this directory with prepared
dependencies for the contract and bounded Inbox tests. Native custody, serial
SDKs and generated consumers have their own gates in the
[verification guide](../../guides/verification.md). Source contracts and tests
do not establish that any unrun gate passed.

### Named invocation inputs

A generated Invocation carries up to 64 named slots. Missing keys are absent and present nil is a value. Names are ASCII identifiers up to 64 bytes. All copied roots start at depth zero and share 10,000 nodes, 1 MiB content and depth 32. Integers in slots are signed or unsigned 64-bit (`i64::MIN..=u64::MAX`) and cost eight bytes. Up to 64 fenced handles (top-level or nested inside lists, maps or structured extensions) are checked against the original scope and live inventory. Linked dispatch uses ordered name/value pairs under the slots tag. Ordinary copied maps remain data. The 8 MiB frame body allows up to 7 MiB of JSON for escaping and structure. Physical nesting permits 112 levels because a single map edge consumes three JSON levels.
