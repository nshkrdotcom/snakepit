# gRPC channel contract

> Future extension: `extensions/snakepit_grpc` is not part of active workspace
> QC. Its standalone tests do not qualify the live Sub/Bridge stack.

The optional `snakepit_grpc` source application implements
`Snakepit.Core.Binding` over real gRPC. It
depends on Core and transport libraries, and contains no Python interpreter,
Python guest code, worker lifecycle authority or execution pool. A host starts a
Worker endpoint with `binding: Snakepit.GRPC.Binding`; the endpoint owns one
channel session. The host explicitly includes this application in addition to
`snakepit`. Its modules and canonical protobuf asset belong to
`extensions/snakepit_grpc`; they are not folded into the worker package.

This boundary connects to a separately supplied compatible service. The current
Bridge guests and integration consumer use the serial stdio or local channel;
they do not ship a Python gRPC service or TCP gRPC integration fixture.

## Configuration

The consuming host explicitly chooses the gRPC driver’s receive limit:

```elixir
import Config
config :grpc, max_message_length: 8_388_603
```

That setting is global to the `grpc` library. The current library has no
per-channel pre-buffer size setting. A host sharing gRPC with other clients may
choose a larger explicit finite limit, up to 67,108,864 bytes. The binding
requires the global limit to accommodate its configured frame minus the
five-byte gRPC prefix. With a larger host limit, the driver may buffer that
larger amount before this channel rejects a frame over its own 8 MiB limit.
The binding never mutates host application configuration. Dependency config
files are not automatically imported by a downstream Mix application.

```elixir
binding_options = [
  endpoint: "python-worker.example.net:50051",
  worker_id: "worker-a",
  token_file: "/run/credentials/guest-token",
  tls: [cacertfile: "/etc/guest-ca.pem"],
  connect_timeout_ms: 5_000,
  session_ttl_ms: 30_000,
  max_frame_bytes: 8_388_608
]
```

TLS always verifies the peer certificate against the configured CA. Optional
`certfile` and `keyfile` must be supplied together for mutual TLS. The bearer
token file contains one printable ASCII token, at most 4,096 bytes; use a random
secret. Its value enters gRPC authorization metadata, never a request value or
trace. Session state is redacted from GenServer status reports.

For a deliberate local development fixture, replace `tls` with
`insecure_loopback: true` and use literal `127.0.0.1:PORT` or `[::1]:PORT`.
Hostnames and non-loopback addresses cannot opt out of TLS. Even the loopback
fixture requires bearer authentication. Guest coordinates remain binding
configuration; they do not replace the Core target authority or selector.

## Protocol authority and wire shape

`priv/proto/snakepit_channel.proto` is the canonical protobuf schema. Its service
is `snakepit.channel.Endpoint`, with four unary methods: `Hello`, `Invoke`,
`Close`, and `Renew`. Every request and response is `Frame { protocol: uint32,
body: bytes }`. Protocol `1` uses UTF-8 JSON envelopes. Protobuf only frames the
message; no protobuf `Any`, ETF, Python pickle or arbitrary BEAM term crosses
the channel.

The complete uncompressed message, including protobuf tags, length varint and
the five-byte gRPC prefix, is at most 8,388,608 bytes. For a nonempty JSON body of `n` bytes,
this is `8 + varint_length(n) + n`. Before JSON allocation, a lexical scan
rejects structural nesting beyond 128. Duplicate JSON object keys are rejected.
No decoder interns peer strings as atoms. Neutral values then enforce Core’s
depth 32, 10,000 nodes and aggregate 1,048,576 scalar bytes, including map keys.
Trace metadata and optional scope pool annotations use depth 4, 64 nodes and
4,096 aggregate bytes. All identity fields use Core’s 256-byte UTF-8 bound.

| Method | Request body | Response body |
| --- | --- | --- |
| Hello | `client_id`, expected `worker_id`, `session_ttl_ms`, `max_frame_bytes`, `body_contract` | `worker_id`, `incarnation_id`, `session_id`, `lease_ms`, `max_frame_bytes`, `body_contract`, tagged `capabilities` |
| Invoke | the three session fences plus `request` | the same three fences plus `outcome` |
| Renew | `worker_id`, `incarnation_id`, `session_id` | the same three fences plus `lease_ms` |
| Close | `worker_id`, `incarnation_id`, `session_id` | the same three fences plus `closing: true` |

Hello requires agreement on the configured frame size and lease duration; it
does not silently reduce one side’s policy. Lease durations are 300–300,000 ms.
The client generates one random claim nonce. Failed channel establishment and
transport-unavailable/deadline Hello responses can be retried within the one
connection budget. Repeating Hello with that same nonce returns the same live
session and its original lease; a duplicate does not renew it. The client retains
the first Hello send instant across every retry and derives local expiry from
that instant plus the agreed duration. Each RPC timeout uses the connection
budget remaining at that attempt. Authentication, a different owner’s session, changed fences
and expired/closing claims fail without queueing. Every new connection owner
generates a new nonce. `Invoke` is never retried.

Requests contain exactly `request_id`, `attempt_id`, positive remaining
`budget_ms` (at most 86,400,000), `operation`, `trace` and nullable `scope`.
Operation contains exactly `namespace`, `name`, nullable `ref` (exact operation/interface pair), and tagged `payload`. Trace contains its
three ID fields and tagged metadata. Scope contains the Core fields with its
nullable pool annotation tagged. PIDs, ports and monotonic clock readings never
cross this boundary. The server subtracts its own pre-dispatch elapsed time and
uses the shorter of the supplied duration and gRPC’s remaining deadline.

Outcomes contain exactly `status`, both request IDs, unchanged trace, tagged
`value`, nullable `error` and `worker`. Status is `rejected`, `completed` or
`unknown`. Error contains a bounded binary code/message and tagged details;
worker contains both worker and incarnation IDs. The client validates the
entire envelope and Core outcome against the original request and authenticated
peer before publishing it.

Core values are fully tagged: null, boolean, decimal-string integer, finite
float, UTF-8 string, base64 bytes, list, string-key pair-list map, scope-fenced
handle, and namespaced extension. User maps are always data even when their
keys resemble control fields. Python arbitrary integer conversion is bounded
and chunked; it does not change the process-wide integer conversion setting.

## Ownership, uncertainty and cleanup

`Snakepit.GRPC.Session` monitors the endpoint that called `connect/1`, owns the
channel, and renews at one third of the lease duration. Invocation tasks borrow
the channel without blocking the heartbeat process. Each renewal has a bounded
timeout. A failed renewal, expired local lease or invalid transport budget
marks the session unavailable. The next invocation fails locally as
`not_dispatched`; a transport failure after entering the invocation RPC is
`possibly_dispatched` and never proves the Python operation stopped.

The gRPC library may rebuild its own TCP connection even with Mint adapter
retries disabled. Every call still carries session, worker and incarnation
fences. Transport reconnection does not restore endpoint eligibility, replay
an invocation, recover an unknown outcome or make stale resources usable.

Disconnect makes a bounded best-effort Close call, then closes only its channel.
A Close acknowledgement means admission is closing. It does not prove physical
quiescence or successful user finalizers. A compatible service must serialize
semantic execution while allowing renewal to progress independently. Expiry and
Close must prevent new calls, and cleanup must wait for active execution to
finish. Hung execution or failed finalizers cannot authorize reuse. This binding
never sends an OS kill.
An independent owned lifecycle custodian can reclaim its own containment unit;
an attached endpoint cannot.

A service must declare and bound transport admission independently of its
serial execution lane. This client does not configure a remote server's thread
count or queue limits. A timeout at the host is an observation boundary, not
cancellation evidence. Resource-producing responses still require confirmation
by the original local caller; loss before confirmation cannot publish a usable
scope or handle. A send failure after execution remains uncertain and never
authorizes replay.

## Verification and generation

With the locked dependencies already prepared, run
`mix test --warnings-as-errors --seed 41` from `extensions/snakepit_grpc`.
The existing tests cover strict codec bounds and shapes, authentication
configuration, the actual Hello retry loop, and Session actor renewal/expiry.
They do not qualify a remote gRPC service. A consumer supplying such a service
must qualify its authentication, fences, admission and cleanup over the actual
network boundary.

Edit the frame and RPC declarations in `priv/proto/snakepit_channel.proto`.
The checked-in Elixir modules under `lib/generated/` are the output of
`protoc-gen-elixir` 0.17.1 with the gRPC plugin. From `extensions/snakepit_grpc`
regenerate into an empty directory with the following command.

```sh
protoc -I priv/proto --elixir_out=plugins=grpc:"$output_dir" priv/proto/snakepit_channel.proto
```

Compare the entire output tree with `lib/generated/`, including additions and
removals, before replacing the generated source. No Bridge schema-check script
or generated Python gRPC server is part of the current tree. The gRPC binding
owns client authentication, message limits and session fencing. Serial guest
codec conformance has its own SDK and cross-language checks and does not prove
this transport's interoperability.

Primary library references: [gRPC 1.1.0 connection options](https://hex.pm/packages/grpc/1.1.0/files/lib/grpc/client/connection.ex),
[client message limits](https://hex.pm/packages/grpc/1.1.0/files/lib/grpc/client/message_limit.ex),
[Mint adapter](https://hex.pm/packages/grpc/1.1.0/files/lib/grpc/client/adapters/mint.ex),
[stub RPC options](https://hex.pm/packages/grpc/1.1.0/files/lib/grpc/stub.ex),
[protobuf generation](https://protobuf.hexdocs.pm/readme.html),
[Jason ordered objects](https://jason.hexdocs.pm/Jason.OrderedObject.html), and
[Python gRPC server API](https://grpc.github.io/grpc/python/grpc.html).

## Local binding contract versus the wire

The existing envelope and protocol version establish worker/incarnation/session identity. The local Binding exposes these via hello and sends `{:snakepit_binding_event, binding_ref, {:session_lost, fence}}`. This reference is local-only. Endpoint accepts only the current binding fence. Host-local `Request.requirements` is deliberately not serialized; a remote client is still subject to guest-side authentication, operation authorization and resource checks. Structural capability facts are carried in the existing bounded tagged capabilities map, with schema `snakepit.capabilities/1` and exact versioned namespaces. No new RPC or protobuf field is introduced.

### Body contract and owned-peer authentication

Hello requires `body_contract: "snakepit.body/3"` on both sides and a versioned
capability map. The protobuf service remains protocol 1. Tagged integer text is
canonical and limited to 4096 bytes, and scope generations are unsigned 32-bit.
An owned binding also submits a fresh launch challenge and verifies an HMAC-SHA256
of length-prefixed challenge, worker, incarnation and session identifiers. The
custodian supplies the per-launch credential through controlled containment and
checks the same receipt before admitting the endpoint. Attached sessions never
claim that proof. Expired or abandoned sessions remain retired for that guest
incarnation even after cleanup. Resource-producing responses require local
confirmation by the original owner before the endpoint admits more work.

See [foundation refinement](foundations.md) for operation-bound admission, resource-domain fences and optional profile boundaries. Earlier worker descriptions are specific to the worker profile.
