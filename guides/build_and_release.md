# Build and release checks

**Release boundary.** Lite and Full must coexist in one dependency graph. Each shared OTP app, module and private asset has one source owner. The current flat Weld commands below exercise an isolated Full fixture only. Never ship that projection or rewrite a shared leaf to the Full root in a consumer release. Publication requires a detached mixed consumer with duplicate-owner checks. See [composition policy](https://github.com/nshkrdotcom/docs/blob/main/snake-v2-architecture/20261219/lite.md).

The repository root is tooling only. `core/` and `extensions/` contain independent Mix
projects. The root installs Blitz 0.5.0, Weld 0.20.3 and ExDoc; none belongs in
the Snakepit runtime dependency closure. Component builds retain independent
dependency and build directories. Blitz supplies its documented isolation and
resource scheduling when running the workspace.

## Native source checks

Install Erlang/OTP and Elixir 1.18 or later, with compatible Hex and Rebar tools.
These scripts do not install system runtimes or bypass restricted networks.

```sh
python3 scripts/check_toolchain.py source
scripts/check.sh
```

The source check runs `mix deps.get` at the tooling root,
then uses Blitz for each project's dependency resolution, compilation with
warnings as errors, and native tests; formatting is checked after the other gates. `mix docs` resolves the composition
project's dependencies before its ExDoc build. Pure component projects need no
ExDoc runtime dependency. Individual project entry points remain ordinary Mix:

```sh
cd core/snakepit_core
mix deps.get
mix compile --warnings-as-errors
mix test --warnings-as-errors
```

## Real Weld projection and qualification

```sh
scripts/weld.sh bootstrap
scripts/weld.sh setup
scripts/weld.sh plan --artifact snakepit --format json
scripts/weld.sh project --artifact snakepit --kind full
scripts/weld.sh path --artifact snakepit --kind full
scripts/verify_weld.sh
```

The manifest selects only `core/snakepit`. Weld follows that project's actual
internal dependency closure to select core, worker, gRPC and pool. `:flat`
merges them into the `snakepit` package and `:snakepit` OTP application. The
root tooling project is outside the discovery list. Native application metadata
contains only ordinary extra applications; the host explicitly supervises the
runtime. Flat mode therefore does not need to reinterpret component application
startup callbacks.

`check_projection.exs` reads the generated Mix metadata and file boundaries.
It refuses source-path dependencies, private component app dependencies,
tooling dependencies, Python guest files in Pit, and live source links. This
guard supplements actual Weld qualification; it cannot replace compilation or
tests. Flat mode verifies mapped source suites. Its schema prohibits configured
artifact tests and configured smoke, so this manifest does not invent either.

`verify_weld.sh` forwards additional arguments only to real Weld verification.
For an explicitly signed loopback candidate registry, the documented flags are:

```sh
scripts/verify_weld.sh \
  --registry-url http://127.0.0.1:8765 \
  --registry-public-key /absolute/path/to/public_key
```

That registry must contain every candidate and third-party archive required by
dev/test/runtime qualification, including ExDoc. Weld initializes isolated Hex
homes with the supplied URL and public signing key. `hex_publish_check: false`
disables only the publication dry-run gate; it does not disable exact-archive
Hex consumption or native checks. No script publishes, pushes or installs a
package into the user's applications.

After a clean committed source passes qualification, use real `mix weld
prepare` through the wrapper and retain the returned full bundle identity.
Never describe a projected tree as a qualified package until verification ran.

## Evidence limits

A missing runtime or package is a blocked gate, never a passing skip. The
toolchain checker returns exit code 2 when required tools are absent and labels
qualification `not run`. `source` checks the BEAM toolchain; `grpc` additionally
requires Python `grpc` and `google.protobuf`; `generate` also requires `protoc`,
`protoc-gen-elixir` and Python `grpc_tools`. Tool availability does not establish
that a representative flow passed.

The companion Bridge repository owns the ordinary detached consumer fixture.
Its path lane and signed Hex lane prove different consumption forms. Keep the
source, projected, Hex and live gRPC results separate in the final evidence.

## Supplied tool contracts

Manifest and flat rules: `weld_guides.zip::guides/manifest_reference.md`.
Isolation and exact Hex qualification:
`weld_guides.zip::guides/release_process.md` and
`weld_guides.zip::guides/consumer_repo_integration.md`.
Workspace scheduling: `README_blitz.md` and
`guides_blitz.zip::guides/downstream_integration.md`.
The Med Fabric precedent is
`med_fabric-20261128-112000(1).zip::build_support/weld.exs`.
