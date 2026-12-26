# Verification and evidence

Use the [contract consumer](contract_development.md) and the [shared qualification guide](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/initial-build.md). Keep evidence with source revisions, platform, executable and dependency digests, seed, actual configuration and observed limits.

The neutral consumer covers execution laws without a guest. The Sub adapter consumer exercises real asynchronous custody. The shared serial guest protocol corpus checks three codecs. The Bridge consumer runs generated Python and Rust against persistent external guests, including contention, failures, resource publication and target-specific shutdown. Compare the pinned path with Full using pooling disabled. Never infer physical cleanup from a logical result.

Run the [development examples](https://github.com/nshkrdotcom/snakebridge/tree/main/examples) on Linux and native Windows. Verify each combination separately. Linked clients stay on the original VM. Independent clients use private local storage or an authenticated native agent. Check Linux process-group or Windows Job evidence on the execution host. A controller restart can restore custody for cleanup only. Detached installation has a separate gate. Durable jobs are future work.

The root `mix test` and `mix ci` select only the projects listed explicitly in
`mix.exs`, including the neutral integration consumer. `mix ci` also checks
formatting through the selected project formatters. The dependency-boundary
check uses the same project set. The standalone Jobs and gRPC projects are
future work; their tests and Protobuf regeneration are not part of current QC.
Native/foreign qualification remains separate. Promote a new project only when
its implemented integration is reviewed and added to the workspace.

## Focused native and codec gates

The bounded two-caller/two-member lane model runs with the ordinary asynchronous
Guest history tests in `core/snakepit`. Concrete Guest and Pool histories check
production effects; finite model exploration is not a proof of kernel cleanup.

From the root, `cargo test --locked --manifest-path native/Cargo.toml -p
snakepit-local` exercises the actual helper process over private local IPC,
including identity denial, maximum frames, stalled output, EOF and repeated
handle ownership. It does not open TCP listeners.

Each SDK's ordinary tests check the shared corpus. For seeded differential
qualification, build the existing Rust probe once:

```sh
cargo build --locked --manifest-path native/Cargo.toml -p snakepit-wire --example frame_probe --features serde_json/preserve_order
elixir scripts/check_frames.exs 41 native/target/debug/examples/frame_probe python3
```

Use the actual Rust target path and prepared Python executable on each host
(including `.exe` and the approved signed target directory on native Windows).
The standalone comparison sends one corpus and 512 seeded mutations to the
production codecs, compares contextual acceptance and exact decoded values,
and reports a replay seed and input digest. It builds nothing itself.
