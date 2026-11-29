# Snakepit Worker

An independently supervised endpoint depends only on Core. It can be called
directly or selected by an application's own orchestrator or an optional pool.
No pool starts implicitly.

```elixir
{:ok, endpoint} = Snakepit.Worker.Endpoint.start_link(
  authority_id: "application", id: "worker-a",
  binding: MyBinding, binding_options: connection_options,
  ownership: :attached
)

outcome = Snakepit.Worker.Endpoint.invoke(endpoint, request)
```

The endpoint accepts a `Snakepit.Core.Binding` and runs one request at a time in
supervised tasks. A busy direct endpoint rejects; it has no hidden scheduling
queue. It monitors the original caller, runs a deadline timer, checks nested
handles before dispatch, and quarantines after possible execution with no known
result. Killing an Elixir task or closing a channel does not prove guest code
stopped. Late replies cannot reopen the endpoint or replace a returned outcome.

An executor forwarding through tasks passes `caller: original_pid` separately
from the portable Request. Scope records associate that local monitor with an
opaque owner ID. Passing a handle does not transfer ownership. Owner loss
revokes its scopes and runs serial guest cleanup; failed cleanup quarantines.
Pool selection metadata adds no resource authority, and a pool restart does not
invalidate scopes whose owner, endpoint and incarnation remain alive.

`open_scope/3`, `close_scope/3` and `release/4` use the same binding with operation
namespace `snakepit.resource`. A failed scope open can have an unknown outcome;
the API reports `scope_open_unknown` and never publishes an unconfirmed scope.

Reconnect is explicit and never replays a request. Following uncertainty, a
connection reporting the same incarnation remains quarantined because a socket
alone cannot prove quiescence. A replacement incarnation establishes a new epoch.
Previously issued handles remain stale.

For owned workers, start `Snakepit.Worker.Owned` separately from pools and give
it an explicit provider, durable launch intent, stable `custodian_name`, and
`endpoint:` options. Its `one_for_all` pair contains Lifecycle and Endpoint;
either authority failure restarts only this worker's pair. Endpoint uses the
stable custodian reference, never a PID retained from a previous incarnation.
The provider persists intent,
inspects a recoverable containment identity, launches and proves reclamation.
Capacity stays owned until proof says the original workload is gone. On restart,
the custodian reclaims a recovered workload before launching a replacement.
After a persisted intent, failed recovery or an uncertain launch keeps the
custodian alive and starts one cleanup attempt. A missing launch receipt triggers
inspection of that original intent; it never means the workload is absent.
If Endpoint's readiness handshake fails, the Owned supervisor retains Lifecycle
and leaves its endpoint child unavailable while cleanup runs. Failed cleanup
remains quarantined with capacity held. `Lifecycle.retire/2` can explicitly retry
reclamation; none of these paths launches a replacement automatically.

Lifecycle traps orderly shutdown and gives cleanup a finite best-effort window,
controlled by `shutdown_timeout_ms` (10 seconds by default, at most 60 seconds).
Stopping the controller task on timeout proves nothing about the guest. If the
host dies abruptly or cleanup cannot prove reclamation, the immutable record
remains an obligation for the next cold-start reconciliation. A successful
supervisor stop by itself is never presented as proof that the workload is gone.

`Snakepit.Worker.Systemd` is an explicit Linux provider implementation. It uses
the system manager, fixed `system.slice` containment and unified cgroup v2, with
an immutable private intent record flushed before launch. The intent specifies
an absolute command and OS user; credentials can live in a private environment
file. `Type=exec`, `ExitType=cgroup` and control-group termination are fixed
properties. A receipt checks the unit and invocation identity before stopping it;
capacity is released only after the original subtree is empty or absent and the
unit has stopped with explicit evidence of no queued or running manager job.
`systemctl show --all` represents no job as `Job=`; numeric `Job=0` is also
accepted, while an omitted property is unknown. A queued start can exist
while a unit is still inactive, so inactive state and an empty cgroup alone do
not establish reclamation. Missing or pending job evidence retains custody;
the controller queries all requested properties and never treats missing `Job`
as zero. There is no PID fallback.

This provider requires systemd 254 or later to disable command argument
environment expansion, GNU `timeout`, `sync` and `find`, a private `record_dir`, readable
cgroup evidence and permission to control the configured service. For example,
`provider_options: [record_dir: "/var/lib/snakepit/intents"]` accompanies an intent
such as `%{id: "worker-a", user: "guest-account", command: ["/usr/bin/python3", guest_entrypoint], memory_max_bytes: 1_073_741_824, max_tasks: 64}`.
Memory and task limits are explicit `MemoryMax` and `TasksMax` OS properties;
value/frame limits do not bound guest heap allocation. The same settings may be
supplied in provider options and are resolved into each immutable intent.
Controller commands have a time bound and output bound. Unsupported hosts fail
closed. The provider assumes one local custodian per intent; concurrent lifecycle
authorities need a later fenced ownership mechanism. It is containment of the
assigned workload, not an adversarial code sandbox.

Before any new owned children start, the host calls `provider.reconcile(options)`
once for each exclusively owned store. Snakepit.Runtime supplies this barrier;
a standalone host must call it too. Systemd's reconciliation scans prior records,
including workers no longer in current configuration, and proves their workloads
gone. It validates private regular files, bounded uncompressed records, exact
filename/specification identity, and a bounded inventory. Defaults are 1,024
records and a 60-second controller budget, configurable through `max_records`
and `reconcile_timeout_ms`. Unknown records or incomplete reclamation abort new
startup. Records are retained for later audit and never silently deleted. Two
active services must not share the same store; distributed fencing is a separate
future authority mechanism.

The provider has not been qualified on a live systemd host in the artifact build
environment. Its source and evidence tests make the intended mechanism reviewable;
the actual host crash, descendant cleanup and remote gRPC gates remain explicit.
Attached workers execute through their binding without systemd or kill authority.

Provider decisions follow the primary documentation for
[systemd service lifetime](https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html),
[control-group termination](https://www.freedesktop.org/software/systemd/man/latest/systemd.kill.html),
[literal command arguments](https://www.freedesktop.org/software/systemd/man/latest/systemd-run.html),
[manager jobs and unit state](https://www.freedesktop.org/software/systemd/man/254/org.freedesktop.systemd1.html),
[recursive cgroup population evidence](https://www.kernel.org/doc/html/latest/admin-guide/cgroup-v2.html),
[bounded controller commands](https://www.gnu.org/software/coreutils/manual/html_node/timeout-invocation.html)
and [filesystem synchronization](https://www.gnu.org/software/coreutils/manual/html_node/sync-invocation.html).

An OS launch receipt establishes containment and command execution, not gRPC
readiness. `Binding.connect/1` has a finite readiness budget; the gRPC binding may
retry establishment and its protocol-defined Hello within that budget. It never
retries a guest invocation. Endpoint startup permits that bounded handshake
(`start_timeout` defaults to 60 seconds).

After retirement and proof of reclamation, Lifecycle reports `phase: :gone` and
the endpoint remains quarantined. An explicit host action restarts the whole
Owned child to create a fresh incarnation; it never replays the previous call.

The external guest must also enforce incarnation/session fences and concurrency;
a local serial endpoint cannot control other clients of a shared remote service.
Authentication, encryption and network framing belong to the binding. Python
dispatch and object semantics belong to SnakeBridge.

Run `mix deps.get` and `mix test` here for deterministic binding and lifecycle
contract tests. These test the direct public endpoint, not a substitute for real
network integration. Native execution was unavailable while building the
artifact; the shared verification record lists that gate explicitly.
