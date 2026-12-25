# Snakepit gRPC

This development transport is optional. [Independent stdio](../../guides/direct.md#independent-stdio) reaches the native agent directly through SubInd and does not use gRPC.

The real network binding for `Snakepit.Core.Binding`. This source project depends on snakepit_core, snakepit and the gRPC/Mint/Protobuf/Jason libraries, with no dependency on Pool or Python. It owns the canonical `priv/proto/snakepit_channel.proto` and the Elixir framing, authenticated connection, and leased-session implementation.

See [the channel contract](../../guides/grpc_protocol.md) for exact wire methods, validation limits, authentication, readiness, renewals and failure semantics, and [deployment](../../guides/grpc.md) for host configuration. A consumer supplies its own compatible service. The current SnakeBridge guests use serial stdio or local IPC; no Python gRPC server is shipped in these repositories.

With the locked dependencies prepared, run `mix test --warnings-as-errors --seed 41` here. These component tests cover the client codec, configuration and session owner; serial SDK conformance and Bridge integration qualify their respective boundaries. See [verification](../../guides/verification.md).

Session renewal runs in one monitored operation while the session actor continues
serving checkout, close and owner death. An independent expiry timer retains the
original lease boundary. A correlated successful receipt extends the lease from
its send time only while the previous lease is still live. Late or duplicate
completion cannot revive a lost session. Disconnect work never blocks lease
expiry notification.

Hello retries retain one claim and the original first send time. A duplicate
Hello returns the existing live lease without extending it. Remaining connection
time bounds each retry independently of that original lease expiry.
