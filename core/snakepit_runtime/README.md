# Snakepit Runtime 2.0.0

**Release status:** this is an unreleased, incomplete foundation source candidate. Version `2.0.0` identifies the coordinated source format; it does not assert publication, source closure or qualification.

Explicit host supervision and lifecycle composition over Worker and optional Pool. Loading the library does not silently start a worker topology. Successor recovery is cleanup-only and retains original ownership evidence. Custody providers and application carriers are installed separately.

`Runtime.child_spec/1` prepares immutable provider, diagnostic, subscription and composition owners in the stable supervising host. The same prepared owners and custody-slot table survive a Runtime root, Registry or child-tree restart. A direct host can retain `Runtime.prepare_options/1`'s result and pass those exact options to subsequent `start_link/1` attempts. A different configuration or a dead preparation owner is refused. Replacing a directory or starting a fresh VM does not retire any original native obligation.

Store reconciliation, lifecycle persistence/provisioning/inspection/reclamation and Pool observation callbacks run in finite charged owners. Their result messages, caller deadlines and controller loss do not release a live worker. Only the exact worker's actual DOWN retires its local charge. A restarted store reconciliation is refused while any original Lifecycle effect for that store remains live or its owner is lost. Every provider effect also checks the original Runtime root's liveness before and after the deployment authority callback, including cleanup effects.

Each startup attempt fixes its original end. Status remains available while a callback is blocked; a returned root PID identifies that live composition owner and does not by itself establish workload readiness. A late successful callback cannot revive an expired readiness attempt. A timely new reconciliation that observes actual callback DOWN may release only the same immutable store's exact failed-start admission guards. It does not clear another store's guards or substitute for original-scope native cessation evidence.

The root creates one temporary child tree after reconciliation. Registry/boot loss removes that exact tree before a new one is admitted. Store and worker effect lanes, diagnostics, per-target Pool subscriptions and custody guards remain with the stable prepared host. `Runtime.status/1` reports original store deadlines, charged effects and unresolved dependencies. The Q-15 source producer includes causal root, Registry, startup, authority and subscription histories; these BEAM tests still require the pinned toolchain and actual execution.

See the repository guides for current source limitations, pinned toolchains and qualification commands. MIT; [LICENSE](LICENSE).
