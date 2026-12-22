# gRPC deployment and protocol ownership

The canonical wire schema and complete method/envelope specification live with [the channel contract](grpc_protocol.md). Its `.proto` is owned by Snakepit. The Python implementation of that protocol is shipped by SnakeBridge, beside its semantic guest; Snakepit contains no Python guest/interpreter code.

## Local and networked guests use the same protocol

A worker endpoint receives a binding module and binding options. gRPC is one implementation; neither Worker nor Pool imports its channel/Protobuf structs. The binding authenticates the peer, verifies the configured worker identity and incarnation, negotiates the session/capabilities, and maps neutral requests and outcomes to wire messages.

A remote Python service is already supported by the initial protocol; it does not require a remote BEAM owner. Configure `Target.node` as `:local`, and put the guest's network address in `binding_options[:endpoint]`. Deploy the same Python server beside the Elixir host, in a container, or under another operator's service management.

The default network profile verifies TLS peer identity with an explicit CA and authenticates requests with a bearer secret read from a file. Optional client certificates support mutual TLS. An explicitly named local fixture mode permits literal loopback addresses without TLS, while retaining token authentication. A hostname is not automatically trusted because it happens to resolve locally. Secret values never belong in Core requests, traces, generated bindings, or default status output.

## Explicit host-wide receive policy

The selected gRPC client library exposes its pre-buffer receive limit as application-wide configuration, not a per-channel option. The consuming host must choose it explicitly:

```elixir
import Config
config :grpc, max_message_length: 8_388_603
```

A dependency's `config.exs` is not a host configuration API. Snakepit does not mutate this setting at runtime or silently override another gRPC consumer. A larger explicitly bounded host ceiling may be used when composing other clients; the documented supported ceiling is 64 MiB. In that case memory budgeting must use the larger pre-buffer ceiling, even though this channel rejects frames above its own negotiated limit. The component guide gives the precise byte accounting.

## Session, not socket, establishes authority

The initial guest admits one exclusive authenticated session. Hello uses an idempotent nonce within a finite connection/readiness budget. Repeated Hello can renew the same still-live claim; it cannot resurrect an expired claim. Renew is bounded and independent of the guest execution lock. Closing/expiring a session prevents new admission; it does not prove a running operation or finalizer stopped.

Every invocation carries session ID, worker ID, and incarnation ID. Those fences are checked before semantic execution and again on returned outcomes. A TCP reconnection inside the gRPC client cannot restore an expired resource authority. Invocation RPCs are never retried automatically. A lost post-dispatch reply remains unknown even if the channel later becomes healthy.

The guest has one serial execution gate, bounded transport concurrency, bounded frame/value decoding, bounded scope/handle tables, and one cleanup operation. There is no unbounded semantic work queue behind the network service. Long-running Python remains subject to the host's deadline observation and the operator's process/container resource bounds.

## Binary and semantic contracts

Protobuf frames a versioned JSON envelope. Neutral values are fully tagged: integer decimal text, finite float, text, bytes, lists, string-key maps, namespaced extensions and scoped handles. User data cannot masquerade as envelope metadata. JSON nesting/duplicates, frame bytes, value depth/item/byte counts and identities are checked before interpretation. No peer-supplied strings become atoms.

The operation ABI belongs to its language adapter. The gRPC binding knows no Python import, descriptor, kwargs, exception translation, object layout, or tensor type. The Bridge guest interprets its own namespace and validates nested references before touching Python objects. An incompatible capability is an explicit error, not an accidental fallback to a generic call.

The complete encoded response is bounded before newly exported handles are committed. After commit, failure to deliver the bytes is still uncertain. Publication rollback can protect an unsuccessful encoding; it cannot roll back Python side effects or prove the client did not receive a response.

## Implemented profile and extension limits

The concrete channel is unary invocation plus explicit control operations and pull cursors. It does not advertise push streaming, host callbacks, same-incarnation resume, shared-memory transfer, or durable jobs. Those capabilities require their own demand, authority, lifetime and failure contracts; adding a flag is insufficient. Core's target/value/outcome vocabulary remains reusable when another binding earns such a profile.


## Fenced session loss and capability facts

Local Binding hello exposes the already validated session ID, protocol version, local binding reference and event source. Session loss sends a fenced local event to the Endpoint and is also detected on matching guest session-loss refusal. Old events cannot affect a replacement binding. Session loss changes eligibility immediately, without fabricating cleanup, cessation or an active attempt's settlement. The neutral capability schema uses exact versioned operation identifiers; language-specific feature data stays namespaced. No protobuf service or frame change is required for host-local requirements.

Sources: `0200_architecture_requirements.md`; `snake20261128.zip::snake/historical_designs/01_snakepit_next_gen/new_snakepit_arch/07_language_agnostic_protocol.md`; `snake20261128.zip::snake/historical_designs/06_alternative_runtimes_and_distribution/ferrousbridge/02_a_transport_behaviour_design.md`. Current library constraints and primary references are recorded in the component guide.
