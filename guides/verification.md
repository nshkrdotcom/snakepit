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

The closed manifest schema is `snakepit.foundation.host/1`: `schema`, `target`, `seed`, `tools`, `packages`, `fixture_inputs`. Tool keys are `mix`, `python`, `cargo`, `rustc`, `openssl`; selected tools use actual absolute executable paths. `packages` is either null or the exact artifact/result manifest pair from the package coordinator. The service fixture schema is `snakepit.foundation.fixtures/1` with numeric `address`, `readiness_ms`, `grant_ms`, `hard_ms`, `cleanup_reserve_ms`. Read the source validators for exact bounds. Outputs must be outside governed source.

Q-10 includes the inherited P1/P2 histories. Q-16 runs the production Elixir/Python/Rust codecs against 72 curated vectors and 512 deterministic mutations; it retains original observations before bounded minimization. Relevant native coordinates use verified extracted SDK artifacts and installed Python wheels. Reports require exact witness/test IDs, zero skipped positives, reproducible seed, actual tool/target observations and unchanged source inventory.

Q-19 deliberately fails while its concrete protected-native renewal fixture owner is absent. Some other target/fault joins remain ordinary source work; a first green selection does not imply the complete frozen matrix. Finish all required registry/assertion source before using a report as a release gate.

## Required native evidence

Run Linux GNU and Windows MSVC on x86_64 and aarch64. Preserve actual OS identity, signed artifact verification where selected, routes/trust, original custody identities, independent effect markers and entered/deadline/cancel/completion/join cuts. Join all twelve custody/interaction configurations and both languages. The broader Bridge blind FFI campaign requires independently selected fresh holdouts and its own per-cell thresholds; this coordinator does not substitute for it.
