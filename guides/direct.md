# Direct execution and carrier selection

`Snakepit.Direct.start_link(profile, custody)` starts a single persistent worker with explicit execution policy and explicit process custody. Neither `custody` nor authentication policy is ever guessed from a socket path or channel atom.

## Profile and custody inputs

- **`profile`:** Supplies the reviewed `Catalog`, release and deployment digests, static guest handler descriptor, authenticated session-principal policy, argv/environment overrides, interaction mode (`:managed`, `:custody_only`, or `:hybrid`), and application `:channel`.
- **`custody`** is a map. For local Direct use `%{provider: Snakepit.Sub.Binding}`. Remote Direct adds `:client`, `:namespace`, `:profile` and `:containment`. Independent uses `Snakepit.Sub.Independent` with the selected `SubInd` client, namespace, absolute record path, containment and, for remote execution, the approved profile.

For a prepared local profile, start the guest and wait for readiness before requesting its context:

```elixir
{:ok, pid} = Snakepit.Direct.start_link(profile, %{provider: Snakepit.Sub.Binding})
:ok = Snakepit.Direct.await_ready(pid, 10_000)
{:ok, target, executor, options} = Snakepit.Direct.context(pid)
```

Keep the PID for `Snakepit.Direct.stop/1` and inspect its cleanup receipt. Use `Snakepit.Direct.member/1` to supply a ready member to a pool. The worker checks admission again on every dispatch.

## Selecting an application carrier

| `:channel` configuration | Wire mechanism | Grant & bootstrap discipline |
| --- | --- | --- |
| `:stdio` (default) | PG3 over Sub-managed stdin and stdout. Requires `interaction: :managed`. | Local Direct uses a linked session. Independent and Remote Direct use managed leases. |
| `:local` | Linux abstract Unix socket using OTP `:socket` and `SO_PEERCRED`. | Requires a supported local Linux host and an authenticated local peer. |
| `{:local, helper_path}` | Explicit native relay for a Windows named pipe or a Linux Unix socket. | Both local carriers verify the acquired guest's PID. Remote launch refuses either form before acquisition. |
| `{:carrier, Snakepit.Carrier.TLS, route_map}` | Mutual TLS 1.3 with resumption tickets disabled. | Configure numeric routing and certificate identity separately. The application connection is independent of Sub's agent connection. |

For IPC and TLS, choose `interaction: :custody_only` to disable managed streams or `:hybrid` to capture diagnostics. Both use a fixed application grant. In hybrid mode Snakepit drains stderr. Unexpected stdout is a protocol error. Neither mode grants a new controller access to the old guest conversation.

The SDK's `qualified_linked_custody` setting belongs to a verified Local Direct managed stdio installation. It is not a `Snakepit.Direct.start_link/2` profile key.

## Attached external services (without Sub)

To talk to an independently operated Python or Rust PG3 service whose process lifetime belongs to another system (systemd, Kubernetes, or an external orchestrator), install `Snakepit.Binding.Guest` behind `Snakepit.Worker.Endpoint`:

1. Call `Snakepit.Worker.Endpoint.prepare_options/1` once in the stable supervising host and retain that prepared value across child restarts (standard child specs handle this automatically).
2. Configure the explicit authenticated principal and host admission policy.
3. The foreign SDK validates its static `Descriptor` and runs `factory(SessionContext)` only after mutual TLS authentication succeeds.
4. `Endpoint` acquires zero Sub handles and claims zero authority to stop or signal the external OS process when the conversation closes.

## Development matrix status (through January 1, 2027)

All twelve custody and interaction configurations (`Direct`/`Independent` x `Local`/`Remote` x `Managed`/`Custody-only`/`Hybrid`) have been executed in development with both Python and Rust guests across x86-64 WSL Linux and development-signed Windows (48 combinations, plus all 20 direct cross-host mTLS follow-ups without loopback relays), alongside standalone attached mTLS SDK services without Sub. See [`verification.md`](verification.md) and the shared [qualification record](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/qualification.md) for exact commit pins and remaining pre-release gates.
