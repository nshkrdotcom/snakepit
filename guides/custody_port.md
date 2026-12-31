# Serial guest custody port

`Snakepit.Custody` is the asynchronous effect boundary used by
`Snakepit.Worker.Guest`. Each adapter checks the requested scope against actual execution evidence. Native record conversion belongs only to the provider extensions; the neutral Custody module retains opaque identity, canonical bytes and provider/digest commitments.
Sub does not depend on Snakepit. The linked adapter depends on Sub Direct;
the Independent adapter depends on SubInd and its private intent store.

The selected adapter implements these callbacks:

```elixir
begin(profile, original_session_id, absolute_deadline, token)
command(adapter_state, token, command, absolute_deadline, trace)
message(adapter_state, message)
terminate(adapter_state)
```

The first three return `{newest_adapter_state, events}`. `message/2` returns
`:unmatched` only for unrelated messages. `terminate/1` releases local
observation and binding ownership; it never claims physical cleanup. Each token
is an endpoint-local reference. The original session ID is the 16-byte custody
identity generated before acquisition, distinct from the guest handshake's
session ID. The deadline is an absolute local monotonic millisecond value.

The shell installs logical pending state before each effect and commits the
newest returned adapter state before processing all returned events. It executes
one state or effect step per GenServer callback and yields to the mailbox after
32 steps. Acquisition, native I/O, encoding, definition preparation and caller
publication are explicit effects. Terminal correlation, bounded pure result
assessment and logical settlement occur together in the transition that consumes
the receipt. A later event in the same adapter batch cannot cancel assessment or
move the receipt's deadline observation. The reducer contains no ports, Sub
handles, native tickets, clocks, random generation or process operations.

## Commands and completions

| Command | Completion |
| --- | --- |
| `begin/4` | `{:acquired, token, facts}` |
| `:monitor` | `{:result, token, :monitor, %{subscription: id, observation: facts}}` |
| `{:ack_monitor, id, sequence}` | `{:result, token, :ack_monitor, :ok}` |
| `{:demonitor, id}` | `{:result, token, :demonitor, :ok}` |
| `{:read, channel, cursor, maximum}` | `{:result, token, :read, read}` |
| `{:ack, channel, cursor}` | `{:result, token, :ack, %{channel: channel, cursor: cursor}}` |
| `{:write, operation_id, offset, bytes}` | `{:result, token, :write, receipt}` |
| `{:await_write, operation_id}` or `{:write_status, operation_id}` | `{:result, token, :write_receipt, receipt}` |
| `:close_stdin` | `{:result, token, :close_stdin, :ok}` |
| `{:renew, sequence}` | `{:result, token, :renew, %{sequence: sequence, remaining_ms: ttl}}` |
| `:status` | `{:result, token, :status, facts}` |
| `:cancel` or `:kill` | `{:result, token, :stop, receipt}` |
| `{:wait, :final}` | `{:result, token, :final, final}` |
| `{:retire, final}` | `{:retired, token, %{final: final, cleanup: cleanup}}` |

Accepted asynchronous effects emit `{:accepted, token}` before completion.
Command failure is `{:failed, token, failure}`. Binding-wide loss is
`{:lost, failure}`. A failure contains a bounded Core error, effect certainty
(`:not_applied`, `:possible` or `:applied`), pending tokens and original identity.
An unsent later command cannot erase an earlier accepted Independent prepare.
Neither native acceptance nor caller timeout proves execution or cleanup.

Facts retain original identity, full canonical provider record and its commitment, attachment generation, freshness, containment,
phase, OS PID, cleanup, stdin offsets and state, output boundaries, lease, root
and final evidence, event sequence and retained bytes. For Managed/Hybrid interaction, output channel maps have integer `next` and `ack` boundaries plus original validated stream evidence. CustodyOnly has absent managed streams, represented as nil; absence must not be fabricated into captured output.
Notifications are `{:observation, subscription, sequence, facts}`. Reads retain
`channel`, `cursor`, `next_cursor`, `data`, `eof?` and optional gap. Writes retain
operation ID, input offset, accepted/written byte counts and receipt state.
The native final result is projected without dropping root or stream evidence.

A native drain timeout or read failure is a truncated end marker. Preserve the
reason for diagnostics. End stderr without retry. Retire on truncated stdout
and await separate physical cleanup evidence.
A positive stderr gap advances and acknowledges the cursor with a diagnostic.
A stdout gap loses protocol integrity. EOF is explicit; empty non-EOF cannot
spin. Terminal bytes are consumed before acknowledgment. A copied receipt
followed by EOF stays completed while the endpoint retires; a closed stream
cannot authorize a new handle publication.

## Acquisition and retirement

Linked acquisition performs `Sub.spawn_async`, binds that original session and
requires authoritative matching running evidence before guest hello. A retained
failed startup is resolved through `Sub.lookup` for the original session; no new
session replaces it. Stop while acquisition is pending retains one cleanup token.

Independent acquisition plans exact START bytes, stores the exclusive intent,
prepares, connects with the original claim and starts once. Cancellation before
prepare suppresses new acquisition. Accepted prepare remains an obligation even
if a later connect or START command is definitely unsent. The adapter continues
original cleanup without obtaining a new execution context.

Retirement requires final cleanup for the requested containment. Independent
retirement syncs matching local proof, forgets the local SubInd handle and
registration, and only then removes the local intent. Forgetting that handle
closes its local binding; the native terminal catalog record remains available
until explicit native namespace retirement. Reclaim requires a matching portable anchor and lease from authorized
inspection. Use matching Sub controller and agent builds at the [coordinated source candidate](../README.md).
Fence the previous controller before recovery. A locked live attachment
requires takeover at the observed epoch and cleanup of the original session.

An unlocked terminal record still carries its original identity. For
`settled`, verify the acquired scope, sync confirmation and remove local intent.
For `never_started`, only discard the exact unconfirmed intent. The result has
`cleanup: :not_started` and no acquired scope. No terminal path requests
operator reclaim. Missing or inconsistent evidence keeps the obligation open.

A failed forget or local intent deletion retains evidence. The Pool receives a
retired disposition only after provider retirement and any accepted preparation worker have actually terminated. On uncertain
closure it retains the exact granted debt when the endpoint goes down.

## Local carrier

The carrier sends the complete encoded guest frame, including its four-byte
length prefix. Its maximum physical frame is 8,388,612 bytes. The port uses
bounded queues and `nosuspend`: `:busy` means this frame was not accepted and
can be retried under the same original deadline. The reducer retains one unsent
frame and one retry timer. `:accepted` is never replayed; subsequent loss remains
ambiguous. The helper's output writer is separate from reactor progress.

Before Hello completes, the application body is additionally limited to 32,768
bytes. After admission, the exact selected body limit applies to each exchange.
The private native SEND command carries the remaining original deadline and
that numeric body bound before the opaque complete frame. Both controller and
native helper reject excess lengths before an application body is allocated;
there is no older SEND-layout fallback. Protected STOP keeps separate queue
room and its acceptance never replaces original process exit and disposal.
