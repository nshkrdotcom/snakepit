# Snakepit

Snakepit owns foreign-execution admission, scope/worker identity and external-resource lifetime. `Snakepit.Pool.Model` is pure. `Snakepit.Runtime` is explicitly supervised by the host. The common types/value codec and Python guest SDK are owned here; SnakeBridge depends on them once.

## Architectural API

```elixir
children = [
  {Snakepit.Runtime,
   registry: MyApp.ForeignRegistry,
   authority: "my-application/local",
   pools: ["interactive", "batch"]}
]

server = Snakepit.Runtime.pool(MyApp.ForeignRegistry, "interactive")
{:ok, scope} = Snakepit.open_scope(server)
:ok = Snakepit.close_scope(server, scope)
```

This starts real local ownership processes, not Python. The eventual activated gRPC profile also needs the host's single upstream gRPC client supervisor; the skeleton does not require it to open an unused scope. Source contracts expose request submission, cancellation, scopes and closed stream/callback entrypoints. A scope belongs to its creator; copying it to another process grants no authority.

`Outcome.status` distinguishes `:rejected`, `:completed` and `:unknown`. A dispatched timeout is never evidence that execution stopped. The pure model retires that exact worker incarnation, invalidates its scopes and retains physical capacity until exact absence is observed. No implicit retry, rebind, failover or remote object transfer occurs.

The declared asynchronous `start_request/2` and `await/1` surface lets a future long-lived scope owner remain responsive between submission and waiting, with owner-only cancellation. Its Ticket is local (PID/alias/deadline), excluded from portable values and currently unavailable before any accepted work. It creates no extra per-request process.

## What is implemented

Typed contract data, local scope/monitor supervision, deterministic bounded admission/retirement/close models, value validation/tagged wire mapping, stream-window decisions, a generic Python SDK, and independent Python/JavaScript transport probes. ExUnit tests specify local ownership and compilation contracts. Their presence is not a passing result.

## What remains deliberately unavailable

The production Linux systemd/cgroup-v2 lifetime provider, durable journal effects, external worker/effect interpreter, authenticated gRPC channel, generated protobuf stubs and live callback/stream routing. Public execution refuses these effects. No fake guest or in-memory substitute is silently installed.

The accompanying architecture docset specifies these boundaries and the exact limits of verification. This is an architectural review artifact, not a production support claim.
