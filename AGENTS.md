# Greenfield RFC 002

## Active scope

The root `mix.exs` (`blitz_workspace`) is authoritative: `projects` lists
routine QC; its comments identify active qualification-only fixtures. Other
child Mix projects are future work. Keep them out of active dependencies, shared
tests, CI, formatting and analysis. Future projects may run their own tests.
Promote a project only after its implemented integration is reviewed.

Before work and on resumption, refresh the [whole-system working method](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/working-method.md). Trace affected ownership and failure paths. Simplify at the responsible layer, preserve guarantees and remove obsolete paths. Consolidate evidence in existing consumer scenarios and qualify coherent changes together.

- Read guides/contract_development.md before changing the public surface. This stage is contract-first. Keep client examples, acceptance cases and the current architecture aligned.
- No backward compatibility. Never support pre-existing data, old sessions, obsolete schemas or historical releases while this instruction remains. Delete superseded code, configuration, tests and guidance as part of the change. Current-format recovery after a crash is a separate feature. Never delete a user's actual data.
- Specify an observable contract first. Exercise public APIs as a consumer. Keep fixtures small, explicit and isolated. Every ExUnit case uses async: true. No global mutations, serial groups, fixed ports, sleep-driven ordering, hidden skips or success on unavailable features.
- No mandatory developer environment variables. Prefer arguments, explicit options, project-relative defaults and child-local settings. Deployment environment reads belong to host runtime configuration. No credentials in logs or generated output.
- Use project-local builds and real consumer tests. Never claim qualification from a skeleton or prerequisite check. Coordinate sibling changes only within the assigned scope.
- Keep neutral guest wire SDKs in Snakepit. SnakeBridge owns language semantics and generation. The direct contract consumer must run without Python, Rust, a pool or a service manager.
