# Snakepit gRPC

This development transport is optional. [Independent stdio](../../guides/direct.md#independent-stdio) reaches the native agent directly through SubInd and does not use gRPC.

The real network binding for `Snakepit.Core.Binding`. This source project depends on snakepit_core, snakepit and the gRPC/Mint/Protobuf/Jason libraries, with no dependency on Pool or Python. It owns the canonical `priv/proto/snakepit_channel.proto` and the Elixir framing, authenticated connection, and leased-session implementation.

See [the channel contract](../../guides/grpc_protocol.md) for exact wire methods, validation limits, authentication, readiness, renewals and failure semantics, and [deployment](../../guides/grpc.md) for host configuration. The Python server belongs to SnakeBridge.

Run `mix deps.get`, `mix compile --warnings-as-errors`, and `mix test --warnings-as-errors` here for native component checks. Bridge owns the cross-language schema and actual caller integration gates. See [verification](../../guides/verification.md).


Session renewal runs in one monitored operation while the session actor continues
serving checkout, close and owner death. An independent expiry timer retains the
original lease boundary. A correlated successful receipt extends the lease from
its send time only while the previous lease is still live. Late or duplicate
completion cannot revive a lost session. Disconnect work never blocks lease
expiry notification.
