# Composition and ownership

A host can use the same approved serial guest pinned or scheduled. An invocation never chooses its own implementation, deployment or principal.

| Package | Responsibility |
|---|---|
| snakepit_core | Portable request, outcome, scopes, catalog, policy and explicit Inbox infrastructure |
| snakepit | Direct API, execution authority, serial guest framing and attached transports |
| snakepit_sub | Local VM-bound acquisition through sub |
| snakepit_sub_ind | Local or authenticated Independent acquisition, durable intent and cleanup through `sub_ind_core`. The host application adds `apps/sub` (`:sub`) for `SubInd.Local` (local) or `SubIndRemote` (remote, with `config :sub, native: false` for zero-Rust controllers). |
| snakepit_pool | Optional scheduling over Core targets or pinned member descriptors |
| snakepit_runtime | Optional named resolution, supervision and lifecycle inventory |

The future projects `extensions/snakepit_grpc` (attached gRPC) and
`extensions/snakepit_jobs` (job persistence) are separate Mix packages with
standalone tests. Neither is selected by the active workspace.

The host selects either Snakepit adapter or both. The Independent adapter depends on the BEAM controller core. The host adds `apps/sub` for provider implementations. By default it builds both local helpers. A remote controller can set `config :sub, native: false` to omit both executables while keeping the `sub_host` modules. Supply the provider in the custody map. Only the Independent provider keeps intent records. Physical proof comes from the selected Sub provider. Runtime can use Pool when explicitly included. A pinned guest starts no Snakepit Runtime authority registry, scheduler, gRPC or durable service manager. The selected custody application's baseline is separate: ordinary Sub starts its own registry and supervisors.

## Scheduling

Collect one descriptor per ready endpoint using `Snakepit.Worker.Guest.member/1`. Start a supervised pool with those `members:` and pass the result of `Snakepit.Pool.context/1` to the application. Fixed members are pinned for the pool lifetime. Replace a lost deployment with fresh descriptors. An old scope cannot transfer to a replacement.

The coordinator receives the route and deadline. A selected member reserves its own single slot for that owner and attempt. The owner submits directly. A competing pool cannot claim that slot. A queued deadline refuses work. A deadline after dispatch cannot imply termination. Confirmation stays in the original process. Require actual terminal or containment evidence before reusing resources. The host owns stopping every endpoint independently of scheduler lifetime.
