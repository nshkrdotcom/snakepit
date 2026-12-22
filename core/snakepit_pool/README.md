# Snakepit Pool

Scheduling is optional. Start with the [Direct consumer](../../guides/direct.md) when developing guest integrations. It provides the baseline for measuring any added scheduling cost.

An optional scheduler over explicit Core targets and an injected executor. Copied calls need only invoke/3. The pool rejects unavailable resource controls before queueing and subscribes only when the complete eligibility group is present. This source project depends only on Core. Worker, gRPC and Python are absent from its dependency graph.

`Snakepit.Pool.Model` owns deterministic admission, reservations, physical queue removal and first-admissible draining. `Pool.Policy` is a pure selection contract; the default is round robin among members available to this coordinator. `Snakepit.Pool` owns the local mailbox, timers, caller monitors and bounded dispatch tasks. It implements `Core.Service`.

A reservation does not grant exclusive physical capacity against direct callers or another pool. The endpoint remains the final execution gate. The pool never claims guest cessation after a task dies and never automatically retries an uncertain operation. It derives scoped affinity from the endpoint identity already in the scope, so no separate affinity table can outlive or contradict the resource authority.

Start it with `workers: targets`, `executor: MyExecutor`, and per-instance `max_active`, `max_queue`, and optional `policy`. The initial composition exposes an `implementation` option to replace the whole pool service, independently of its selection policy. A consumer implementing its own `Core.Service` does not need to use this coordinator.

See [execution](../../guides/execution.md) and [ownership](../../guides/ownership.md) for exact settlement and restart semantics. Run `mix test` here for pure and coordinator contracts. The delivered tests are executable specifications, with native execution unverified in the authoring environment.
