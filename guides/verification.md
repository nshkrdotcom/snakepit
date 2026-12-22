# Verification and evidence

Use the [contract consumer](contract_development.md) and the [shared qualification guide](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/initial-build.md). Keep evidence with source revisions, platform, executable and dependency digests, seed, actual configuration and observed limits.

The neutral consumer covers execution laws without a guest. The Sub adapter consumer exercises real asynchronous custody. The shared PG2 corpus checks three codecs. The Bridge consumer runs generated Python and Rust against persistent external guests, including contention, failures, resource publication and target-specific shutdown. Compare the pinned path with Full using pooling disabled. Never infer physical cleanup from a logical result.

Run the [development examples](https://github.com/nshkrdotcom/snakebridge/tree/rfc/002-v2-architecture/examples) on Linux and native Windows. Verify each combination separately. Linked clients stay on the original VM. Independent clients use private local storage or an authenticated native agent. Check Linux process-group or Windows Job evidence on the execution host. A controller restart can restore custody for cleanup only. Durable jobs and installed packages have separate gates.
