# gRPC deployment and protocol ownership

> Future extension: `extensions/snakepit_grpc` is not part of active workspace
> QC. Its standalone tests do not qualify the live Sub/Bridge stack.

The canonical wire schema and complete method/envelope specification live with
[the channel contract](grpc_protocol.md). The optional `snakepit_grpc` application
owns its `.proto` and client implementation. A consumer supplies a compatible
service. The current Bridge Python and Rust guests use the serial SDK protocol
over stdio or local IPC; neither repository ships a Python gRPC server.

## Explicit attached service

A worker endpoint receives a binding module and binding options. gRPC is one implementation; neither Worker nor Pool imports its channel/Protobuf structs. The binding authenticates the peer, verifies the configured worker identity and incarnation, negotiates the session/capabilities, and maps neutral requests and outcomes to wire messages.

A compatible remote service does not require a remote BEAM owner. Configure
`Target.node` as `:local` and put the service's network address in
`binding_options[:endpoint]`. The operator owns the service's deployment and
physical lifecycle. The binding grants no custody authority over that process.

The default network profile verifies TLS peer identity with an explicit CA and authenticates requests with a bearer secret read from a file. Optional client certificates support mutual TLS. An explicitly named local fixture mode permits literal loopback addresses without TLS, while retaining token authentication. A hostname is not automatically trusted because it happens to resolve locally. Secret values never belong in Core requests, traces, generated bindings, or default status output.

## Explicit host-wide receive policy

The selected gRPC client library exposes its pre-buffer receive limit as application-wide configuration, not a per-channel option. The consuming host must choose it explicitly:

```elixir
import Config
config :grpc, max_message_length: 8_388_603
```

A dependency's `config.exs` is not a host configuration API. Snakepit does not mutate this setting at runtime or silently override another gRPC consumer. A larger explicitly bounded host ceiling may be used when composing other clients; the documented supported ceiling is 64 MiB. In that case memory budgeting must use the larger pre-buffer ceiling, even though this channel rejects frames above its own negotiated limit. The component guide gives the precise byte accounting.

## Session, not socket, establishes authority

The channel requires one exclusive authenticated session. Hello uses an
idempotent nonce within a finite connection budget. A repeated Hello returns the
same live claim and its original lease without renewal. The client retains the
first send time across retries; each attempt uses only the connection time still
remaining. Renew is bounded and must progress independently of semantic
execution. Closing or expiring a session prevents new admission; it does not
prove a running operation or finalizer stopped.

Every invocation carries session ID, worker ID, and incarnation ID. Those fences are checked before semantic execution and again on returned outcomes. A TCP reconnection inside the gRPC client cannot restore an expired resource authority. Invocation RPCs are never retried automatically. A lost post-dispatch reply remains unknown even if the channel later becomes healthy.

A compatible service must bound transport admission, serial execution, frame and
value decoding, resource inventory and cleanup. The client cannot infer these
server limits from its own receive ceiling. Long-running foreign execution
remains subject to the host's deadline observation and the operator's process or
container resource bounds.

## Binary and semantic contracts

Protobuf frames a versioned JSON envelope. Neutral values are fully tagged: integer decimal text, finite float, text, bytes, lists, string-key maps, namespaced extensions and scoped handles. User data cannot masquerade as envelope metadata. JSON nesting/duplicates, frame bytes, value depth/item/byte counts and identities are checked before interpretation. No peer-supplied strings become atoms.

The operation ABI belongs to its language adapter. The gRPC binding knows no
Python import, descriptor, kwargs, exception translation, object layout or tensor
type. The service interprets its advertised namespaces and must validate
references before touching foreign objects. An incompatible capability is an
explicit error.

Resource-producing results require confirmation by the original local owner
before the endpoint admits more work. Foreign side effects cannot be rolled back
by a failed send or local publication. Loss before confirmation keeps the local
scope or handle unavailable and leaves physical cleanup to its actual authority.

## Implemented profile and extension limits

The concrete channel has unary Invoke plus Hello, Renew and Close. It does not
implement push streaming, host callbacks, same-incarnation resume, shared-memory
transfer or durable execution. Those profiles retain their separate demand,
authority, lifetime and failure requirements described in
[foundations](foundations.md).


## Fenced session loss and capability facts

Local Binding hello exposes the already validated session ID, protocol version, local binding reference and event source. Session loss sends a fenced local event to the Endpoint and is also detected on matching guest session-loss refusal. Old events cannot affect a replacement binding. Session loss changes eligibility immediately, without fabricating cleanup, cessation or an active attempt's settlement. The neutral capability schema uses exact versioned operation identifiers; language-specific feature data stays namespaced. No protobuf service or frame change is required for host-local requirements.

Current source owners are `extensions/snakepit_grpc/lib/snakepit/grpc/` and
`extensions/snakepit_grpc/priv/proto/snakepit_channel.proto`. Component tests cover
the codec, configuration, Hello retry and Session actor. They do not claim live
service qualification. Library constraints and primary references are recorded
in the channel contract.
