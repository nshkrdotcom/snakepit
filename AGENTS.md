# Snakepit workspace

Snakepit uses `0.15.0` in source after the published Hex version `0.14.0`.

## Evidence and change boundaries

- For an unresolved failure, distinguish **Proven**, **Hypotheses** and **Unknown**. Cite the relevant log values and source locations. Give each hypothesis a distinguishing observation. Never promise a fix or reproducible failure in advance. A passing rerun cannot establish the cause.
- If evidence is missing, preserve the failing operation and its last confirmed progress before changing behavior. Bound diagnostics and exclude credentials, payloads and user state. Distinguish a forced failure from a reproduction of the original incident.
- Preserve timeouts, retries, workload and assertions during diagnosis. Never hide a failure with a sleep, skip or weaker check. Budget changes require measurements and explicit user approval. Use barriers for ordering. Keep throughput measurements separately tagged and outside default tests.
- Respect read-only and no-test requests. Group related changes and run only relevant, authorized checks. Wait for completion without polling. Leave GitHub CI to the user.
- Require explicit approval for version, changelog, release status and policy changes. Check tags and the relevant package registry first. Keep package versions independent of architecture names, protocol versions and breaking rewrites. Never infer publication from a manifest.
- Commit, amend, tag, push or publish only when explicitly authorized for the changes in question. On a stop or handoff, issue no further commands. Report the last observed state and identify anything unverified.
- Lead documentation with the user's task. Keep version banners and CI summaries out of introductions. Describe proposals conditionally. Avoid em dashes, en dashes and lists of bold labels followed by colons.

## Active scope

The root `mix.exs` (`blitz_workspace`) is authoritative: `projects` lists
routine QC; its comments identify active qualification-only fixtures. Select host-required native/service fixtures explicitly
from fixtures/foundation/tests. They are not default neutral test discovery.

Before work and on resumption, refresh the [whole-system working method](../docs/snake-v2-architecture/working-method.md). Trace affected ownership and failure paths. Simplify at the responsible layer, preserve guarantees and remove obsolete paths. Consolidate evidence in existing consumer scenarios and qualify coherent changes together.

- Read guides/contract_development.md before changing the public surface. This stage is contract-first. Keep client examples, acceptance cases and the current architecture aligned.
- Use direct cutovers without compatibility code for old sessions, data formats or schemas. Preserve the actual release history. Delete superseded code, configuration, tests and guidance as part of the change. Current-format recovery after a crash is a separate feature. Never delete a user's actual data.
- Specify an observable contract first. Exercise public APIs as a consumer. Keep fixtures small, explicit and isolated. Every ExUnit case uses async: true. No global mutations, serial groups, fixed ports, sleep-driven ordering, hidden skips or success on unavailable features.
- No mandatory developer environment variables. Prefer arguments, explicit options, project-relative defaults and child-local settings. Deployment environment reads belong to host runtime configuration. No credentials in logs or generated output.
- Use project-local builds and real consumer tests. Never claim qualification from a skeleton or prerequisite check. Coordinate sibling changes only within the assigned scope.
- Keep neutral guest wire SDKs in Snakepit. SnakeBridge owns language semantics and generation. The direct contract consumer must run without Python, Rust, a pool or a service manager.
