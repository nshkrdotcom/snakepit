# Verified prepublication package consumers

`mix snakepit.packages` is the single DIST-C05 preparation and verification
coordinator. Its owner is this existing qualification project. It prepares the
three public Rust SDKs together, the sixteen Hex packages, and both Python SDKs.
The nine Hex graphs are the closed inventory in `graphs.json`; configuration
cannot rename a weaker witness into a required graph.

`packaged_not_verified` and `exported_not_verified` are intermediate states.
Only real commands and real consumers can produce `executed_passed`. No command
publishes to a registry or supplies publication permission. Native signatures,
blind holdouts and the full foundation matrix remain their own gates.

## Original operation admission across VMs

The `prepare` and `verify` commands share the fixed account-local admission
scope with `snakepit.qualify run` and `prepare-native-renewal`. Before any native
operation, the coordinator atomically acquires
`ADMISSION_ROOT/snakepit-native-qualification/active`.
On Linux, `ADMISSION_ROOT` is `.snake-foundation/qualification-admission` under
the single account home in protected `/etc/passwd` matching all four actual
UIDs in `/proc/self/status`. Ambiguous, set-ID or nonlocal account records refuse.
On Windows, the approved host account must already have one absolute `REG_SZ`
`AdmissionRoot` at `HKEY_CURRENT_USER\Software\SnakeFoundation\Qualification`.
The coordinator reads it through OTP `win32reg`, requires an absolute expanded
path, and closes that original registry handle. Host preparation supplies this
account configuration and its directory permissions; an absent value refuses.
Neither platform derives authority from `HOME`, `USERPROFILE`, `APPDATA`,
`LOCALAPPDATA`, `XDG_STATE_HOME`, the checkout, or the result path.
This directory is outside source trees, exported capsules and fresh result roots.
Another VM cannot acquire the same scope while it exists. This is an enforced
admission exclusion, not a claim of machine-wide containment.
The receipt records the actual absolute root. Preserve the original account
database/profile authority across restarts. Changing that authority, account,
mount namespace or host requires an explicit old-obligation review; changing a
launcher environment cannot select a different scope. This is not authority to
edit the account database or registry while any original obligation remains.

Only successful original completion plus all command/service owner retirement
joins removes the directory. Exceptions, failed assertions, missing retirement,
VM termination and incomplete receipt publication retain it. Preserve its
`lease.json`, the original logs, installed binaries and cleanup authority. Do
not remove it because a PID disappeared, a deadline expired, or a newer result
directory exists. The tool supplies no reset, timeout eviction or takeover.
An accountable local engineer must establish sufficient actual original-scope
cessation or a separately enforced nonconflicting resource partition before
changing an abandoned operational exclusion. A saved receipt alone is not that
evidence. Read-only `check-result` remains available for inspecting retained
results. Exclusion release does not change any failed result into a pass.

Run `mix test test/operation_admission_test.exs` on the pinned native host. Its
actual two-VM cut abandons the first operation and proves refusal in the second
before any effect; it also holds retirement, checks incomplete publication, and
runs separate VMs with different launcher home/profile environments against the
same actual account authority. The Windows authority is a real host prerequisite,
not a fake registry fixture or a skipped positive cell.

## Inputs and preparation order

Use the approved toolchain: OTP 29.1.2, Elixir 1.20.5-otp-29, Rust 1.98.0,
Python at least 3.13, and Hex **2.8.0**. The TOML projection adapter uses
`toml` **0.7.0** in this qualification project only. Install approved tools and
prepare their genuine dependency caches before an offline run. The coordinator
records actual `--version` output and requires exact equality with the selected
strings; a version written in configuration is not evidence of execution.

The `cargo`, `mix`, and `python` tool entries name the actual installed
executable or script files. Select the real Cargo binary in the approved
Rust 1.98.0 toolchain and the real Python 3.13 executable; a rustup symlink or
generic Python symlink is not a pinned executable route. The machine-channel
helper also refuses symlink/reparse components in its executable path. Keep
the selected installation and its version observations in the environment
receipt. Native Windows Mix uses its actual `.bat`/`.cmd` file plus the pinned
command processor, with bounded file inputs instead of inline program text.

Every finite Cargo, Mix and Python preparation, consumer and version command
uses the copied `fixtures/native_scope.py` owner through `Packages.NativeScope`.
The original BEAM command, Python helper, gated bootstrap and selected tool
have separate acquisition and exit observations. The bootstrap records the
selected tool's actual PID and original wait; neither its own PID nor the
helper's PID substitutes for that target. Linux keeps the original subreaper
scope until every adopted child has been waited and no children remain.
Windows assigns the gated bootstrap to its original non-breakaway Job before
activation and observes that Job's actual empty accounting. A tool exiting
after a descendant closes inherited output cannot retire that descendant.

Both original output readers must reach EOF and join. The outer charged BEAM
owner checks the exact input/helper/image pins, nested acquisition/wait
receipts, channels and scope observations before it can release its command
lane. The fixed clock probe consumes the same original deadline as the helper;
receiving the probe never refreshes the command budget. Constructor uncertainty,
missing observation or unresolved cleanup retains the original charge and
prevents a later case from escaping it. Actual retirement and logical success
are separate: successful commands also require the selected target's original
wait with exit zero and an unchanged executable identity.

Raw environment values remain only in private execution input files. Retained
results contain per-key value commitments and exact input hashes, together with
the original nested observations. `check-result` validates those retained joins
after transfer without reopening an unavailable worker tool or inventing a
local equivalent. Every consumer graph joins the exported scope helper's exact
source hash and size. Windows target venv redirectors remain inside the Job;
the scope helper itself starts from the separately pinned native Python image.

1. Regenerate and verify the real workspace Cargo locks and required Mix locks
   from the reviewed manifests. The source-only delivery deliberately supplies
   no invented lock checksum. Run the prescribed source checks before pinning.
2. Produce actual generated Python and Rust wrappers, exports, deployments and
   authoring inventories with Bridge's reviewed pipeline. Prepare actual
   installed guests, routes, trust and credentials on the target host. These
   artifacts must already be pinned in the host inputs.
3. For prebuilt qualification, prepare the combined **sixteen helper** native
   assets (two helpers × two variants × four targets), using Sub's native host
   producer and verified merge. The agent bundle is separate. The coordinator
   accepts only `native-manifest.json` and the exact helper asset names named in
   that manifest. It excludes producer build caches/logs and never constructs a
   signature or native seal. A source-mode run may set `native.bundle` to null.
4. Generate complete source manifests with the engineering delivery producer
   after source and mechanical text regeneration are stable. Supply the exact
   manifest paths and actual SHA-256 values. On Linux, executable bits are
   observed. On native Windows, reviewed archive/Git mode intent remains
   explicit; a filesystem stat is not executable-bit proof.
5. Prepare already-published external dependencies. `cargo_registry` is a
   finite approved Cargo registry cache, not a fabricated SDK registry. Export
   only Hex package/registry cache data (`cache.ets`, `registry.ets`, `packages`)
   into `hex_home`. Account configuration and credentials are rejected. Supply
   actual build/runtime wheel files and `--require-hashes` requirement files.
   `build` must be installed in the isolated Python build environments; direct
   backend experiments do not substitute for this selected command.
6. Create a host configuration following `configuration.schema.json`. Run
   `inputs` to pin actual inventories. Keep the configuration and resulting
   inputs outside all three source hash domains.

The raw configuration has these exact top-level members:

| Member | Required content |
|---|---|
| `tools` | `cargo`, `mix`, `python`; exact observed `cargo_version`, `mix_version`, `python_version`; `hex_version: "2.8.0"` |
| `external` | Absolute `cargo_registry`, `hex_home`, `build_requirements`, `runtime_requirements`; lists of absolute `wheels` and `runtime_wheels` |
| `native` | One of the four GNU/MSVC `target` values, `variant: full|lean`, `mode: source|prebuilt`, and `bundle: null` or `{directory, manifest_sha256}` |
| `host_inputs` | Absolute path to the actual pinned host input JSON described below |
| `source_manifests` | Exactly `sub`, `snakepit`, `snakebridge`, each `{path, sha256}` |

Paths in executable arguments must be absolute. Native Windows command-script
paths and arguments must avoid shell metacharacters; variable program text is
written to a pinned file rather than interpolated into a command. Tools, keys,
routes and namespaces are environment prerequisites, not guessed defaults.

## Host inputs

The common document has schema `snakebridge.artifact-inputs/1`. Every selected
positive is required to work; an unsupported or unavailable result is a failure.
The source-owned witnesses validate their exact semantic fields.

* `generated.python` and `generated.rust`: `module`, `wrapper_path`,
  `wrapper_sha256`, `exports_path`, `exports_sha256`, `release_id`, `profile`,
  `calls`. The exports hash equals the release identity. The profile contains
  `language`, `digest`, `manifest`, `manifest_sha256`, `exports`, and its exact
  approved local/remote `binding`. Each call history includes copied values,
  retained/borrowed/released/stale references and scope close. Runtime-only
  also supplies the explicit copied-value oracle input.
* `authoring.python` and `authoring.rust`: `inventory_path`, `inventory_sha256`,
  `frontend`, `preferred`, `deployment_policy`, `plan_id`, and the reviewed
  linked `policy` where required. These are real recorded DiscoveryIR or
  reflection inventories. Semantic provenance is preserved byte for byte.
* `principal` and `sessions`: exact approved host identity plus the Direct,
  Independent, both-providers, pooled-Independent and external-service session
  inputs consumed by the Bridge artifact witness. Separate installation
  bindings may select distinct approved carrier/custody configurations for the
  same release. No credential or provider choice is made by an invocation.
* `runtime_config_path` and `runtime_config_sha256`, when needed: pinned BEAM
  runtime configuration for actual namespaces/trust/deployments. Credentials
  themselves stay in approved host storage. The coordinator supplies the
  selected native mode and variant before dependency compilation.
* `sub`: exact `artifacts`, `host_id`, `route`, `direct`, `independent` fields
  used by Sub's standalone package witness. The remote agent must expose real
  Direct and Independent profiles and independently configured TLS lanes.
* `remote_only_path`: the actual child-only PATH for a BEAM remote controller
  with no `cargo`, `rustc` or `rustup` executable. This PATH applies to dependency
  compilation and the remote witness. The latter verifies absence and executes
  both remote modes; setting native mode to none alone is insufficient.

Preparation copies and pins wrappers, exports, deployment manifests, authoring
inventories and runtime configuration into the capsule. Verification rewrites
only those artifact locations to the exported capsule and consumer directories.
Actual installed guest/credential/route references remain explicit host inputs.
They must refer to approved installations rather than the source checkouts.

## Exact coordinator commands

All variables below denote absolute paths selected and recorded by the
engineering agent. The operator does not fill in implementation or merge files.
Run the first three commands from `snakepit/integration/contracts`, after its
real locked dependencies have been prepared:

```sh
mix snakepit.packages inputs --repositories "$REPOSITORIES" --configuration "$HOST_CONFIG" --output "$INPUTS"
mix snakepit.packages prepare --repositories "$REPOSITORIES" --inputs "$INPUTS" --output "$PACKAGE_ROOT"
mix snakepit.packages export --artifacts "$PACKAGE_ROOT/artifacts.json" --output "$CAPSULE"
```

`REPOSITORIES` contains the three actual working repositories named `sub`,
`snakepit`, `snakebridge`. `PACKAGE_ROOT` and `CAPSULE` must be new directories
outside those trees. `prepare` records command logs and actual package hashes.
On failure, keep the failed output and original process/resource obligations;
use a new output directory after a reviewed correction.

The Cargo projection expands authoritative inherited package/dependency/lint
metadata and compares actual Cargo metadata. It preserves all files selected by
`cargo package --list`. One fresh workspace contains exactly the three SDKs and
runs one `cargo package --workspace --registry crates-io --offline --no-verify`.
No `--no-verify` result is a consumer pass. The actual generated workspace lock
and projection record accompany the artifacts. Normalized extracted SDK
manifests retain registry versions without qualification patches.

For Hex, every actual tarball is read through the pinned reader. Dependencies,
optional flags, module ownership, source bytes and archive executable intent
are checked independently of fixture-root overrides. The fixed native bundle
projection has separate provenance from source. Each consumer uses only the
verified package extractions. Native build output and operational installations
are placed in that consumer's fresh results directory, outside the extracted
package trees. Rehashing detects any source mutation.

For Python, both SDKs are built with `python -m build --sdist --wheel
--no-isolation`. Fresh environments install actual hash-pinned files with no
index. A second independent build starts from the safely extracted actual
sdists, and a second runtime install executes the same public consumers.
`-I`, installed origin/version checks and source inaccessibility prevent a
checkout import from satisfying the installed witness.
All coordinator-created environments use `python -m venv --copies`; the command
owner pins the copied interpreter itself and refuses a symlink route.

## Source-inaccessible verification worker

Transfer the exported capsule, the byte-identical host input file and approved
external installed deployments to an isolated worker where the three original
source roots and all preparation source roots are inaccessible. Merely copying
the capsule within the source workspace does not meet this condition. Do not
delete or rename immutable originals to manufacture the condition.

The capsule includes a finite tool-only coordinator source projection with its
real lock. It contains no product modules and needs no original checkout. From
`CAPSULE/coordinator`, compile this tool with build/dependency paths **outside**
the pinned coordinator source directory. For example, on Linux:

```sh
env MIX_ENV=package MIX_BUILD_PATH="$WORKER_BUILD" MIX_DEPS_PATH="$WORKER_DEPS" HEX_HOME="$CAPSULE/hex-home" HEX_OFFLINE=1 mix deps.get
env MIX_ENV=package MIX_BUILD_PATH="$WORKER_BUILD" MIX_DEPS_PATH="$WORKER_DEPS" HEX_HOME="$CAPSULE/hex-home" HEX_OFFLINE=1 mix compile --warnings-as-errors
env MIX_ENV=package MIX_BUILD_PATH="$WORKER_BUILD" MIX_DEPS_PATH="$WORKER_DEPS" HEX_HOME="$CAPSULE/hex-home" HEX_OFFLINE=1 mix snakepit.packages verify --artifacts "$CAPSULE/artifacts.json" --graph all --output "$RESULTS" --host-inputs "$HOST_INPUTS"
```

On native Windows, set these variables only on the child `ProcessStartInfo`
environment and invoke the corresponding pinned Mix command. The coordinator
handles the actual Mix `.bat`/`.cmd` launcher. Do not mutate process-global
environment in parallel fixtures. If dependency preparation changes the pinned
coordinator lock or source, verification refuses; resolve the actual dependency
cause and rebuild/export a new capsule.

`--graph remote-only` is independently runnable on the rustless worker and
requires only the Mix tool observation. `--graph all` requires all nine Hex
graphs plus Cargo local-only/TLS and Python wheel/sdist consumers, thirteen
results total. It does not average partial successes. Full target coverage
requires native runs for each required target and variant/mode witness.

## Corrections and evidence

After the isolated worker has completed all thirteen graphs, return its actual
`artifacts.json` and `results.json` to the source host. The source host may join
that retained execution to its still-current sources with:

```sh
mix snakepit.packages check-result --artifacts "$ARTIFACTS" --results "$RESULTS" --repositories "$REPOSITORIES"
```

This read-only join verifies the exact artifact commitment, native selection,
thirteen distinct passing graphs and every current governed source byte. Each
graph additionally retains its exact package/witness source pins, actual command
retirement receipts and language/provider observations. Empty or partial Bridge
observations, missing installed Python profiles and outer helper exits without
their original machine-child receipt are refused. Its
state is `recorded_execution_verified`; it does not execute the artifact worker
again. A changed source tree requires preparation and detached verification of a
new capsule. Sub's full gate consumes this join with explicit
`--package-artifacts` and `--package-results` arguments. Its separate
`packages prepare ABS_INPUTS ABS_PACKAGE_ROOT ABS_CAPSULE` command delegates
preparation and export to this coordinator. Running verification directly after
preparation on the source host remains refused.

Run `mix test test/package_closure_test.exs` on the pinned host. The tests include
an actual Hex build/readback with a deliberately omitted executable declaration,
TOML semantic drift, omitted/optional dependencies, path/case/tamper failures,
remaining live source rejection, detached authoring inventory use and a real
nonzero child exit. These tests are source-complete fixtures; an unexecuted test
is not a pass.

Missing locks/caches/tools/hosts, invalid manifests, wrong signatures, changed
extractions, a failed positive and unobserved process retirement remain explicit
failures. Correct the owning producer or consumer, regenerate affected artifacts,
repin input identities and rerun the affected tests and detached graph. Never
replace registry-version dependencies with live sibling paths, alter a required
graph, invent a checksum, disable certificate verification or call a refused
capability qualified. The complete result API used by FFI accepts only the
matching thirteen-result `executed_passed` record and rechecks actual Cargo
artifact and extraction identities.

### Direct-child diagnostics and native scope histories

The lower-level `capture_command.py` helper separates bounded machine stdout from diagnostic
stderr and pins the executable before launch and afterward. Before scheduling
create it writes a distinct acquisition-intent receipt with the original end,
one attempt identity and actual creator PID. An OS create can block its event
loop; a timeout cannot prove that no child will appear. If the original end or
cancellation wins, the same owner writes pending evidence and remains charged
through late return and cleanup, including repeated caller cancellation. Final
receipts cannot overwrite the original intent/pending outcome. A permanently
pending create leaves the outer coordinator failed with a named unresolved
obligation. Output or receipt I/O failure cannot count as success or infer
descendant cessation. Child PID/root-exit facts also use the bounded parent
diagnostic channel. Run `python3.13 -B test/capture_command_test.py -v` for the
real-child causal regression suite; this is separate from actual Cargo/Mix
consumer qualification.

That direct-child receipt never establishes descendant cessation and cannot
fill a current package graph's required `snake.packages.native-scope/1` command.
The finite production coordinator uses the separate scope owner above. Its
source-owned Python suites are runnable from `integration/contracts`:

```sh
python3.13 -B test/native_scope_owner_test.py -v
python3.13 -B test/native_scope_cli_test.py -v
```

They exercise actual original waits/readers, held closed-output descendants,
failed kill, constructor uncertainty, original expiry and a selected private
Python environment. The BEAM integration and pure receipt/argv checks remain
owned by `test/package_closure_test.exs` and `test/native_scope_test.exs`; run
those with the approved Mix/OTP toolchain. A Python helper pass supplies no
Cargo, Mix, Windows, ARM64 or complete DIST-C05 result.
