# Snakepit Worker 2.0.0

**Release status:** this is an unreleased, incomplete foundation source candidate. Version `2.0.0` identifies the coordinated source format; it does not assert publication, source closure or qualification.

Distinct owned Guest and attached Endpoint authorities share final admission. PG3 protocol4 conversations, local/TLS carriers and Binding.Guest.Session own bounded effects. Native custody normalization belongs to provider extensions. Current-plus-one-old Endpoint debt and bounded late metadata retain original ownership without replay or application adoption.

See the repository guides for current source limitations, pinned toolchains and qualification commands. MIT; [LICENSE](LICENSE).

## Startup and retained effects

`Snakepit.Worker.Endpoint.start_link/1` creates the control owner before invoking the
binding connector. It can return an Endpoint whose readiness is still `:unready`.
Call `Snakepit.Worker.Endpoint.await_ready(endpoint)` before pinning it for direct
use. The default wait is 10,500 ms; an explicit wait must be an integer from 1 to
10,500 ms. A failed wait does not establish that a connector, connection or native
resource has retired. The Endpoint retains the original connector through its
actual monitored termination and retains a late connection until its own close
has been observed. Its status exposes retained callback categories.

Non-stdio Guest carrier preparation, acquired-peer binding, frame effects and
physical close run in one retained carrier owner. The original startup end still
governs acquisition and readiness. A late carrier preparation cannot reopen the
Guest. Its 64-cell VM carrier account reserves capacity before starting an effect
actor and retains blocked or retiring actors after forced Guest termination or
account restart. Only actual original actor termination releases that actor's
cell. Native Local relay retirement additionally requires its original exit-status
event; closing a BEAM Port or accepting a cancellation does not substitute for
that event. Carrier and diagnostic accounts have separate fixed capacities.

Diagnostic callbacks use a shared VM account with 64 fixed cells across Worker
and Pool observation shells. Each cell admits one event and drops excess events.
Blocked, retiring and orphaned callback workers continue to consume their cells.
The account retains those cells across its own restart and releases them only on
actual worker termination. Diagnostic delivery is best effort and grants no
execution or cleanup authority. This finite diagnostic account does not assert a
complete bound on all foreign heaps, subscriber mailboxes or installation-wide
native resources.

These are source changes in an incomplete candidate. The Elixir lifecycle tests,
native Rust producers and Windows cancellation/startup histories require their
own pinned toolchains and actual native hosts. The complete native protected
renewal join and the complete EXP-B/EXP-C same-session fixture producers remain
ordinary source work; Python adapter test results do not complete those gates.
