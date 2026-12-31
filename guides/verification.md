# Verification and evidence

**Release status:** this is an unreleased, incomplete foundation source candidate. Version `2.0.0` identifies the coordinated source format; it does not assert publication, source closure or qualification.

Source implementation, inspected source, historical claims, actual execution and qualification are separate observations. Python source tests executed on Linux do not certify Rust, BEAM, Windows, ARM64, packaged artifacts, signatures or real Sub custody. A pure reducer witness does not prove native CHALLENGE/PING progress.

## Reproducible source tests

Use the pinned BEAM and Rust toolchains. Ordinary project tests remain in their `test` trees; the root workspace lists the six libraries plus the neutral contracts project. `mix test --warnings-as-errors --seed 41` must pass without serial groups, sleeps, hidden skips or unavailable-feature positives. Repeat affected laws after every correction.

From this repository root, a Python source inventory run is:

```sh
python3.13 -B tools/qualify_python_sdk.py --output /absolute/out/python-sdk.json --target x86_64-unknown-linux-gnu --openssl /absolute/path/to/openssl
python3.13 -B tools/generate_frames.py --check
```

Use the actual matching target and native interpreter on each host. The runner records interpreter, source hashes, tool identity, consumed test IDs, failures and skips. Windows cancellation/completion/join tests are selected on native Windows, not counted as Linux passes.

## Semantic coordinator

From `integration/contracts`:

```sh
mix snakepit.qualify run --case Q-10 --host-manifest /absolute/host.json --output /absolute/out/q10
mix snakepit.qualify run --case all-pit --host-manifest /absolute/host.json --output /absolute/out/all-pit
```

The closed manifest schema is `snakepit.foundation.host/1`: `schema`, `target`, `seed`, `tools`, `packages`, `fixture_inputs`, `repository`. Tool keys are `mix`, `python`, `cargo`, `rustc`, `openssl`; selected tools use actual absolute executable paths. `packages` is either null or the exact artifact/result manifest pair from the package coordinator. The service fixture schema `snakepit.foundation.fixtures/1` contains `schema`, `address`, `readiness_ms`, `grant_ms`, `hard_ms`, `cleanup_reserve_ms` and `windows_signing`. Exact package inputs remain in the host manifest. Read the source validators and [native renewal instructions](../integration/contracts/qualification/native-renewal.md) for the exact bounds and independent renewal input schema. Outputs must be outside governed source.

Q-10 includes the inherited P1/P2 histories. Q-16 runs the production Elixir/Python/Rust codecs against 72 curated vectors and 512 deterministic mutations; it retains original observations before bounded minimization. Relevant native coordinates use verified extracted SDK artifacts and installed Python wheels. Reports require exact witness/test IDs, zero skipped positives, reproducible seed, actual tool/target observations and unchanged source inventory.

Q-15 contains 26 distinct ownership assertions, including actual original socket retirement after Endpoint generation loss and reuse of the prepared owner across Runtime/root/Registry/worker-tree restart. Q-17 contains 18 distinct transport assertions. Its source prepares one target-native TLS fixture and one local helper fixture, signs final Windows bytes under the selected policy, records actual Cargo artifacts and runs the required named histories individually. Prefix/body deadlines, nonreading writes, finite authentication candidates, wrong identity/ALPN/version, pre-bind admission, local cancellation cuts and an independently live sibling have separate causal owners. Oversized-prefix tests hold the body until original native closure. Their source is not a claim that the four target executions occurred.

Q-19 has a concrete protected-native CHALLENGE/PONG producer for installed Python and Rust Remote Direct guests while the foreign handler remains held. Use its `prepare-native-renewal`, `assemble-native-renewal` and `run --case Q-19` commands with the exact retained deployment and host pins. Required native targets, failure histories and other provider joins remain distinct ordinary source obligations; a positive Q-19 slice cannot substitute for them. Finish all required registry/assertion source before using a report as a release gate.

Qualification, native fixture, codec, signing and package commands share the finite native scope owner. Original helper exit, selected tool wait, both reader joins and actual Linux subreaper/Windows Job cessation are separate facts. The fixed clock probe and helper consume one original deadline. The selected tool's PID is observed inside the gated bootstrap; bootstrap exit alone cannot fill a target identity or nested native receipt. Current package graphs require this complete source-owned scope receipt and the exact exported helper pin. Run the local `integration/contracts/test/native_scope_owner_test.py` and `native_scope_cli_test.py` suites under Python3.13 for their explicit native histories; BEAM integration and four-target qualification require their own owning executions.

## Required native evidence

Run Linux GNU and Windows MSVC on x86_64 and aarch64. Preserve actual OS identity, signed artifact verification where selected, routes/trust, original custody identities, independent effect markers and entered/deadline/cancel/completion/join cuts. Join all twelve custody/interaction configurations and both languages. The broader Bridge blind FFI campaign requires independently selected fresh holdouts and its own per-cell thresholds; this coordinator does not substitute for it.
