# Builds, artifacts and release status

This workspace pins Elixir 1.20.5, OTP 29.1.2 and Rust 1.98.0. The Python SDK requires Python 3.13 or later. The package inventory records exact dependencies for each project independently. The selected native targets are GNU Linux and MSVC Windows for x86_64/aarch64.

Locks and generated artifacts must come from their genuine producers. Do not manufacture checksums, signatures, seals or native programs. Existing incompatible lock bytes are preserved only under non-executable `evidence/regeneration`. Regenerate the real Cargo workspace lock and contracts Mix lock with the pinned toolchains, inspect exact dependency/feature changes and run the corresponding package and runtime gates. From `integration/contracts` run `mix snakepit.frames` to regenerate the PG3 corpus from `contracts/frame-source.json` and its Python source-package copy. Use `mix snakepit.frames --check` to check both byte for byte. Edit and review the guest schema directly in `contracts/pit-guest.schema.json`.

Run the finite [package coordinator](../integration/contracts/qualification/packages/README.md) for detached prepublication validation. A successful `hex.build`, Cargo package archive or wheel creation is insufficient. Verify extraction, dependency identities, forbidden source escape and genuine installed consumers. Prior publication availability is not a prerequisite.

Windows signing credentials and timestamp services remain external. Sign final executables before final byte hashes and semantic deployment sealing. Verify the selected trust policy; any later mutation invalidates that evidence. Native ARM64 execution is distinct from cross-compilation or emulation.

No release/publication authority is inherited from historical prompts. No new commit is invented from a source hash. A final engineering session must finish actual builds, all native/platform gates, defect correction, manifests and real commits only after the remaining ordinary source work is closed.
