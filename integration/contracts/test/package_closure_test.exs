# Compile the exact finite owner source into an isolated fixed test namespace.
# Expected unresolved-child evidence cannot fence unrelated async package tests.
for namespace <- ["Snakepit.PackageChildDebtFixtureCommand", "Snakepit.PackageLateExitFixtureCommand"],
    source <- ["command_lane.ex", "command.ex"] do
  path = Path.expand("../lib/snakepit/qualification/packages/" <> source, __DIR__)
  File.read!(path)
  |> String.replace("Snakepit.Qualification.Packages.Command", namespace)
  |> Code.compile_string(path)
end

defmodule Snakepit.PackageClosureTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.Packages
  alias Snakepit.Qualification.Packages.{Cargo, Command, Files, Hex, Generated, Native, PythonImage}
  @graphs Path.expand("../qualification/packages/graphs.json", __DIR__)

  defp temporary do
    path = Path.join(System.tmp_dir!(), "snake-package-#{System.unique_integer([:positive,:monotonic])}")
    File.mkdir!(path)
    on_exit(fn ->
      owners = [Snakepit.Qualification.Packages.CommandLane,
        Snakepit.PackageChildDebtFixtureCommandLane, Snakepit.PackageLateExitFixtureCommandLane]
      retained = Enum.any?(owners, fn owner ->
        Enum.any?(owner.snapshot().obligations, fn row ->
          case Map.get(row, :audit) do
            audit when is_binary(audit) ->
              Path.expand(audit) == path or String.starts_with?(Path.expand(audit), path <> "/")
            _ -> true
          end
        end)
      end)
      unless retained, do: File.rm_rf!(path)
    end)
    path
  end

  defp inputs do
    graph = Files.read_json(@graphs)
    sources = Map.new(~w(sub snakepit snakebridge), &{&1,%{"source_sha256"=>Files.tree_hash([]),"files"=>[],
      "manifest"=>%{"path"=>"/unused-source-manifest","bytes"=>0,"sha256"=>Files.sha("")},"mode_evidence"=>"fixture"}})
    graph = update_in(graph,["witnesses"],&Enum.map(&1,fn w -> Map.put(w,"sha256",Files.sha("fixture")) end))
    Map.merge(graph,%{"schema"=>"snake.packages.inputs/1", "sources"=>sources,
      "tools"=>Map.new(~w(cargo mix python cargo_version mix_version python_version hex_version), fn name ->
        value = cond do
          name == "hex_version" -> "2.8.0"
          name in ~w(cargo mix python) -> Path.join(System.tmp_dir!(), "unused-" <> name)
          true -> "fixture-unused"
        end
        {name, value}
      end), "native"=>%{"target"=>"x86_64-unknown-linux-gnu","variant"=>"full","mode"=>"source","bundle"=>nil},
      "host_inputs"=>%{"path"=>"/unused","bytes"=>0,"sha256"=>Files.sha("")},
      "external"=>Map.new(~w(cargo_registry hex_home wheels runtime_wheels build_requirements runtime_requirements),&{&1,[]})})
  end

  test "the closed package graph rejects omissions, duplicate owners and broad coordinated requirements" do
    original = inputs()
    :ok = Packages.validate_inputs!(original)
    mutations = [
      Map.put(original,"graphs",tl(original["graphs"])),
      put_in(original,["packages","hex"],tl(original["packages"]["hex"])),
      put_in(original,["packages","cargo"],["snakepit-wire","snakepit-wire","snakebridge-guest"]),
      put_in(original,["sources","sub","source_sha256"],String.duplicate("0",64)),
      update_in(original,["packages","hex"],fn packages ->
        Enum.map(packages,fn p ->
          if p["name"]=="snakebridge", do: put_in(p,["requirements","snakepit","requirement"],"~> 2.0"), else: p
        end)
      end)
    ]
    for altered <- mutations, do: assert_raise(ArgumentError,fn -> Packages.validate_inputs!(altered) end)
  end

  test "each package command has a closed parser before operational admission" do
    parser = Mix.Tasks.Snakepit.Packages
    commands = [
      {"inputs", ~w(repositories configuration output)}, {"prepare", ~w(repositories inputs output)},
      {"export", ~w(artifacts output)}, {"verify", ~w(artifacts output)},
      {"check-result", ~w(artifacts results repositories)}
    ]
    for {command, names} <- commands do
      args = Enum.flat_map(names, &["--" <> &1, "/fixture/" <> &1])
      assert length(parser.options!(command, args)) == length(names)
      for invalid <- [tl(args), Enum.drop(args, 2), args ++ [hd(args), "/second"],
          args ++ ["positional"], args ++ ["--undeclared", "/value"]] do
        assert_raise Mix.Error, fn -> parser.options!(command, invalid) end
      end
    end
    assert_raise Mix.Error, fn ->
      parser.options!("export", ["--artifacts", "/fixture", "--output", "/out", "--repositories", "/source"])
    end
    assert parser.options!("verify", ["--artifacts", "/fixture", "--output", "/out",
      "--graph", "remote-only", "--host-inputs", "/host"])[:graph] == "remote-only"
  end

  test "Cargo projection expands authoritative inherited metadata and preserves the actual lint/feature values" do
    root = temporary(); member = Path.join(root,"crates/guest"); File.mkdir_p!(member)
    File.write!(Path.join(root,"Cargo.toml"), """
    [workspace]
    [workspace.package]
    edition = "2021"
    license = "MIT"
    [workspace.lints.rust]
    unsafe_code = "deny"
    [workspace.dependencies]
    snakepit-wire = { version = "=2.0.0", path = "crates/wire", features = ["inherited"] }
    """)
    source = Path.join(member,"Cargo.toml")
    File.write!(source,"""
    [package]
    name = "snakepit-guest"
    version = "2.0.0"
    edition.workspace = true
    license.workspace = true
    [lints]
    workspace = true
    [dependencies]
    snakepit-wire = { workspace = true, features = ["local"] }
    """)
    projected = Cargo.manifest(%{"name"=>"snakepit-guest","version"=>"2.0.0","manifest_path"=>source})
    {:ok, parsed} = Toml.decode(projected)
    assert parsed["package"]["edition"] == "2021"
    assert parsed["lints"]["rust"]["unsafe_code"] == "deny"
    assert parsed["dependencies"]["snakepit-wire"]["path"] == "../snakepit-wire"
    assert parsed["dependencies"]["snakepit-wire"]["version"] == "=2.0.0"
    assert Enum.sort(parsed["dependencies"]["snakepit-wire"]["features"]) == ~w(inherited local)
    refute Map.has_key?(parsed,"workspace")
  end

  test "Cargo metadata comparison detects semantic edits which a copied-file count cannot detect" do
    base = %{"name"=>"snakepit-wire","version"=>"2.0.0","edition"=>"2021","license"=>"MIT",
      "features"=>%{"tls"=>["dep:rustls"]},"dependencies"=>[%{"name"=>"serde_json","req"=>"^1","optional"=>false,"features"=>[]}],
      "targets"=>[%{"name"=>"snakepit_wire","kind"=>["lib"],"crate_types"=>["lib"]}]}
    :ok = Cargo.compare_metadata!([base],[Map.put(base,"manifest_path","different-private-staging-path")])
    for changed <- [put_in(base,["features","tls"],[]),put_in(base,["dependencies",Access.at(0),"req"],"^2"),
                    put_in(base,["targets",Access.at(0),"kind"],["bin"])] do
      assert_raise ArgumentError,fn -> Cargo.compare_metadata!([base],[changed]) end
    end
  end

  test "normalized SDK manifests reject paths and overrides in inline and target dependency forms" do
    manifest = """
    [package]
    name = "snakebridge-guest"
    version = "2.0.0"
    [dependencies]
    snakepit-guest = { version = "=2.0.0", default-features = false }
    """
    assert :ok == Cargo.validate_normalized!(manifest, "snakebridge-guest")
    for suffix <- [
      "\n[target.'cfg(windows)'.dependencies]\nsnakepit-wire = { version = '=2.0.0', path = '../wire' }\n",
      "\n[build-dependencies]\nhelper = { version = '1', git = 'https://invalid.example/helper' }\n",
      "\n[dev-dependencies]\nsnakepit-wire = { version = '^2.0.0' }\n"
    ] do
      assert_raise ArgumentError, fn -> Cargo.validate_normalized!(manifest <> suffix, "snakebridge-guest") end
    end
    assert_raise ArgumentError, fn ->
      Cargo.validate_normalized!("patch = { crates-io = {} }\n" <> manifest, "snakebridge-guest")
    end
    assert_raise ArgumentError, fn ->
      Cargo.validate_normalized!("workspace = {}\n" <> manifest, "snakebridge-guest")
    end
  end

  test "the package environment selects a real copied Python executable that the command owner can pin" do
    root = temporary()
    python = System.find_executable("python3.13") || System.find_executable("python.exe") ||
      raise("actual Python3.13 with venv/ensurepip is required")
    ctx = %{output: root, tools: %{"python" => python}, env: [], logs: Path.join(root, "commands"),
      fixtures: Path.expand("../qualification/packages/fixtures", __DIR__)}
    interpreter = Snakepit.Qualification.Packages.Python.create_environment!(ctx, "runtime")
    assert File.lstat!(interpreter).type == :regular
    {result, receipt} = Command.run!(interpreter,
      ["-I", "-c", "import sys; assert sys.version_info >= (3,13); assert sys.prefix != sys.base_prefix; print('ISOLATED_COPIED_INTERPRETER')"],
      root, [], ctx.logs, 30_000)
    assert result =~ "ISOLATED_COPIED_INTERPRETER"
    assert receipt["root_exit_observed"] and receipt["output_complete"] and receipt["owner_down_observed"]
    helper = Path.expand("../qualification/packages/fixtures/capture_command.py", __DIR__)
    {machine, native} = Command.machine!(interpreter,
      ["-I", "-c", "import json,os,sys; print(json.dumps({'pid':os.getpid(),'prefix':sys.prefix,'base':sys.base_prefix,'executable':sys.executable}))"],
      root, [], ctx.logs, python, helper, 30_000)
    observed = Files.json(machine)
    assert observed["pid"] == native["os_pid"]
    assert observed["prefix"] != observed["base"]
    assert Path.expand(observed["executable"]) == Path.expand(interpreter)
    assert native["output_complete"] and native["root_exit_observed"]
    assert native["owner_pid"] == native["helper_command"]["os_pid"]
    assert native["selected_program"] == interpreter
    assert native["selected_program_sha256"] == Files.sha(File.read!(interpreter))
    assert native["launcher_sha256"] == native["executable_sha256"]
    if match?({:win32, _}, :os.type()) do
      image = receipt["native_python_image"]
      assert image["pyvenv_cfg"] != nil
      assert image["path"] == receipt["launcher"] and image["sha256"] == receipt["launcher_sha256"]
      assert native["native_python_image"] == image
      assert native["launcher"] == image["path"]
    end
    {scoped, tree} = Snakepit.Qualification.Packages.NativeScope.run!(ctx, interpreter,
      ["-I", "-c", "import json,os,sys; print(json.dumps({'pid':os.getpid(),'prefix':sys.prefix,'base':sys.base_prefix,'executable':sys.executable}));sys.stderr.write('SEPARATE_SCOPE_DIAGNOSTIC')"],
      root, [], 30_000)
    child = Files.json(scoped)
    assert child["prefix"] != child["base"]
    assert Path.expand(child["executable"]) == Path.expand(interpreter)
    assert tree["program"] == interpreter and tree["launcher"] == interpreter
    assert tree["helper_command"]["os_pid"] == tree["ownership"]["owner_pid"]
    [original] = tree["ownership"]["commands"]
    assert child["pid"] != original["os_pid"]
    assert child["pid"] == original["target"]["os_pid"]
    assert original["target"]["wait_observed"] and original["target"]["exit_code"] == 0
    assert original["root_exit_observed"] and original["retired"]
    assert original["stdout"]["eof"] and original["stdout"]["reader_joined"]
    assert original["stderr"]["eof"] and original["stderr"]["reader_joined"]
    assert original["scope"]["original_scope_observed"]
    assert File.read!(tree["result"]["stderr"]["path"]) == "SEPARATE_SCOPE_DIAGNOSTIC"
    assert :ok == Snakepit.Qualification.Packages.NativeScope.validate_receipt!(tree)
    assert Snakepit.Qualification.Packages.NativeScope.succeeded?(tree)
    if match?({:win32, _}, :os.type()) do
      assert tree["native_python_image"]["pyvenv_cfg"] != nil
      assert original["scope"]["kind"] == "windows_job"
      assert original["scope"]["active_processes"] == 0
    else
      assert original["scope"]["kind"] == "linux_subreaper"
      assert original["scope"]["no_remaining_children"]
    end
  end

  test "Python native-image input pins retain the actual config and reject environment aliases" do
    root = temporary()
    scripts = Path.join(root, "Scripts"); File.mkdir!(scripts)
    base = Path.join(root, "base"); File.mkdir!(base)
    launcher = Path.join(scripts, "python.exe")
    image = Path.join(base, "python.exe")
    # Explicit non-executed parser fixtures, never native interpreter artifacts.
    File.write!(launcher, "redirector validator fixture")
    File.write!(image, "native-image validator fixture")
    config = Path.join(root, "pyvenv.cfg")
    File.write!(config, "home = " <> base <> "\ninclude-system-site-packages = false\n")
    expected = PythonImage.capture!(launcher, {:win32, :nt})
    assert expected == %{"path" => image, "sha256" => Files.sha(File.read!(image)),
      "pyvenv_cfg" => %{"path" => config, "sha256" => Files.sha(File.read!(config))}}
    plain = PythonImage.capture!(image)
    for key <- ["__PYVENV_LAUNCHER__", "__pyvenv_launcher__"] do
      assert_raise MatchError, fn -> PythonImage.launch!(image, plain, [{key, launcher}]) end
    end
    File.write!(config, "home = " <> base <> "\nhome = " <> base <> "\ninclude-system-site-packages = false\n")
    assert_raise MatchError, fn -> PythonImage.capture!(launcher, {:win32, :nt}) end
  end

  test "an override never hides a missing Hex requirement or incorrect optional flag" do
    package = %{"name"=>"snakebridge","version"=>"2.0.0","requirements"=>%{
      "snakepit"=>%{"requirement"=>"2.0.0","optional"=>false}}}
    metadata = %{"name"=>"snakebridge","app"=>"snakebridge","version"=>"2.0.0","licenses"=>["MIT"],
      "files"=>["README.md","LICENSE","lib/bridge.ex"],"requirements"=>%{
        "snakepit"=>%{"app"=>"snakepit","requirement"=>"2.0.0","optional"=>false}}}
    :ok = Hex.validate_metadata!(metadata,package,~w(snakepit snakebridge))
    for bad <- [Map.put(metadata,"requirements",%{}),put_in(metadata,["requirements","snakepit","optional"],true),
                put_in(metadata,["requirements","snakepit","requirement"],"~> 2.0")] do
      assert_raise ArgumentError,fn -> Hex.validate_metadata!(bad,package,~w(snakepit snakebridge)) end
    end
  end

  test "Hex selected closures include required providers and exclude unselected optional packages" do
    artifacts = [%{"name"=>"base","metadata"=>%{"requirements"=>%{}}},
      %{"name"=>"owner","metadata"=>%{"requirements"=>%{"base"=>%{"optional"=>false},"pool"=>%{"optional"=>true}}}},
      %{"name"=>"pool","metadata"=>%{"requirements"=>%{}}}]
    assert Hex.closure!(%{"packages"=>["base","owner"]},artifacts) == ["base","owner"]
    assert_raise ArgumentError,fn -> Hex.closure!(%{"packages"=>["owner"]},artifacts) end
    assert_raise ArgumentError,fn -> Hex.closure!(%{"packages"=>["base","owner","owner"]},artifacts) end
  end

  test "detached Bridge witness joins one actual graph record and retains its semantic observations" do
    result = validator_observation("external-service")
    encoded = JSON.encode!(result)
    assert Hex.witness_result!("compiler diagnostic\n" <> encoded <> "\n", "external-service") == result
    for output <- ["no result\n", encoded <> "\n" <> encoded,
      JSON.encode!(Map.put(result, "graph", "runtime-only")),
      JSON.encode!(Map.put(result, "status", "failed")),
      JSON.encode!(Map.put(result, "observations", nil))] do
      assert_raise ArgumentError, fn -> Hex.witness_result!(output, "external-service") end
    end
  end

  test "pinned real Hex build/readback preserves metadata, source bytes and declared executable intent" do
    assert Code.ensure_loaded?(Elixir.Hex.Tar)
    assert Elixir.Hex.version() == "2.8.0"
    mix = System.find_executable("mix") || raise("actual Mix executable required")
    for declared <- [true,false] do
      root = temporary(); File.mkdir!(Path.join(root,"bin"))
      File.write!(Path.join(root,"bin/probe"),"#!/bin/sh\nexit 0\n")
      File.write!(Path.join(root,"README.md"),"Artifact reader fixture\n")
      File.write!(Path.join(root,"LICENSE"),"MIT fixture notice\n")
      File.write!(Path.join(root,"mix.exs"),"""
      defmodule ReaderFixture.MixProject do
        use Mix.Project
        def project, do: [app: :reader_fixture, version: "2.0.0", description: "Pinned artifact reader fixture",
          deps: [], package: [licenses: ["MIT"], links: %{"Source" => "https://example.invalid/fixture"},
          files: ["mix.exs", "README.md", "LICENSE", "bin/probe"], executables: #{inspect(if declared,do: ["bin/probe"],else: [])}]]
      end
      """)
      intent = Files.inventory(root) |> Enum.map(fn entry ->
        Map.put(entry,"mode",if(entry["path"] == "bin/probe",do: "0o755",else: "0o644"))
      end)
      archive = Path.join(root,"fixture.tar")
      Command.run!(mix,["hex.build","--output",archive],root,
        [{"MIX_ENV","package"},{"MIX_DEPS_PATH",nil},{"MIX_BUILD_PATH",nil},{"HEX_OFFLINE","1"}],Path.join(root,"logs"))
      readback = Hex.unpack!(archive,Path.join(root,"extracted"))
      :ok = Hex.validate_metadata!(readback["metadata"],
        %{"name"=>"reader_fixture","version"=>"2.0.0","requirements"=>%{}},["reader_fixture"])
      assert readback["outer_checksum"] == Files.sha(Files.read(archive))
      assert Enum.find(readback["container_inventory"],&(&1["path"] == "bin/probe"))["mode"] == if(declared,do: "0o755",else: "0o644")
      if declared do
        assert :ok == Hex.validate_projection!(readback["container_inventory"],intent)
      else
        assert_raise ArgumentError,fn -> Hex.validate_projection!(readback["container_inventory"],intent) end
      end
    end
  end

  test "authoring inventories and generated consumers remain usable after original input files are removed" do
    root = temporary(); source = Path.join(root,"original-inputs"); File.mkdir!(source)
    asset = fn name, body ->
      path = Path.join(source,name); File.write!(path,body); {path,Files.sha(body)}
    end
    {wrapper,wrapper_hash} = asset.("wrapper.ex","defmodule FixtureGenerated do\nend\n")
    {exports,exports_hash} = asset.("exports.json","{}\n")
    {manifest,manifest_hash} = asset.("deployment.json","{\"fixture\":true}\n")
    {inventory,inventory_hash} = asset.("inventory.json","{\"source_identity\":\"retained\"}\n")
    generated = Map.new(~w(python rust),&{&1,%{"module"=>"FixtureGenerated","wrapper_path"=>wrapper,
      "wrapper_sha256"=>wrapper_hash,"exports_path"=>exports,"exports_sha256"=>exports_hash,"release_id"=>exports_hash,
      "profile"=>%{"manifest"=>manifest,"manifest_sha256"=>manifest_hash},"calls"=>[]}})
    authoring = Map.new(~w(python rust),&{&1,%{"inventory_path"=>inventory,"inventory_sha256"=>inventory_hash,
      "frontend"=>"linked","preferred"=>[],"deployment_policy"=>%{},"plan_id"=>"fixture"}})
    input = Path.join(source,"inputs.json")
    Files.write_json(input,%{"generated"=>generated,"authoring"=>authoring})
    capsule = Path.join(root,"capsule"); File.mkdir!(capsule)
    prepared = Generated.prepare!(Files.artifact(input),capsule)
    File.rm_rf!(source)
    Enum.each(prepared["artifacts"],&Files.verify_artifact!/1)
    consumer = Path.join(root,"consumer"); File.mkdir!(consumer)
    staged = Generated.stage!(prepared["input"]["path"],consumer,%{"name"=>"authoring","native_mode"=>"none"},
      %{"variant"=>"full","target"=>"x86_64-unknown-linux-gnu"}) |> Files.read_json()
    for {_, info} <- staged["authoring"] do
      assert String.starts_with?(info["inventory_path"],capsule<>"/")
      assert Files.sha(Files.read(info["inventory_path"])) == inventory_hash
    end
    refute File.exists?(Path.join(consumer,"lib"))
  end

  test "unsafe paths, case-folded parents and mutated extracted bytes refuse before consumer work" do
    for paths <- [["../x"],["A/x","a/y"],["A","a"],["x","x/y"],["CON.txt"],["x:stream"]],
      do: assert_raise(ArgumentError,fn -> Files.unique!(paths) end)
    root = temporary(); File.write!(Path.join(root,"sdk.rs"),"approved")
    inventory = Files.inventory(root)
    File.write!(Path.join(root,"sdk.rs"),"altered")
    assert_raise ArgumentError,fn -> Files.verify_inventory!(root,inventory) end
  end

  test "native packaging copies exactly sixteen pinned helper assets and catches changed bytes before staging" do
    source = temporary()
    products = for product <- ~w(subd subd_ind),
      target <- ~w(x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu x86_64-pc-windows-msvc aarch64-pc-windows-msvc),
      variant <- ~w(full lean) do
      # These are explicit synthetic packaging bytes, not native executables or
      # signature evidence. The installation witness must execute real assets.
      bytes = "synthetic packaging fixture #{product}/#{target}/#{variant}"
      digest = Files.sha(bytes)
      suffix = if String.ends_with?(target, "-windows-msvc"), do: ".exe", else: ""
      name = "#{product}-#{target}-#{variant}-#{digest}#{suffix}"
      File.write!(Path.join(source, name), bytes)
      %{"product" => product, "target" => target, "variant" => variant,
        "name" => name, "sha256" => digest, "size" => byte_size(bytes)}
    end
    path = Path.join(source, "native-manifest.json")
    manifest = %{"schema" => "sub.native/2", "family_version" => "0.2.0",
      "protocol" => %{"major" => 3, "minor" => 0}, "products" => products}
    Files.write_json(path, manifest)
    pin = Native.pin_bundle!(%{"directory" => source, "manifest_sha256" => Files.sha(Files.read(path))})
    output = temporary()
    prepared = Native.materialize!(pin, output)
    stage = temporary()
    staged = Native.stage!(prepared, stage)
    assert length(staged) == 17
    assert Enum.all?(staged, &String.starts_with?(&1["path"], "priv/bundle/"))
    assert Enum.count(staged, &(&1["mode"] == "0o755")) == 8
    :ok = Files.verify_inventory!(stage, staged)
    first_path = Path.join(source, hd(products)["name"])
    original = Files.read(first_path)
    File.write!(first_path, "changed after pin")
    assert_raise ArgumentError, fn -> Native.materialize!(pin, temporary()) end
    File.write!(first_path, original)
    for changed <- [Map.put(manifest, "products", tl(products)),
                    Map.put(manifest, "products", [hd(products), hd(products) | Enum.drop(products, 2)]),
                    put_in(manifest, ["products", Access.at(0), "name"], "native-manifest.json")] do
      Files.write_json(path, changed)
      assert_raise ArgumentError, fn -> Native.pin_bundle!(%{"directory" => source,
        "manifest_sha256" => Files.sha(Files.read(path))}) end
    end
    assert_raise ArgumentError, fn -> Native.validate_pin!(nil, "prebuilt") end
    assert :ok == Native.validate_pin!(nil, "source")
  end

  test "source-inaccessible verification rejects a still-live checkout before any child command" do
    root = temporary(); source = Path.join(root,"source"); File.mkdir!(source)
    receipt = Path.join(root,"artifacts.json")
    Files.write_json(receipt,%{"schema"=>"snake.packages.artifacts/1","state"=>"packaged_not_verified",
      "source_roots"=>[source],"staging_roots"=>[]})
    output = Path.join(root,"results")
    assert_raise ArgumentError,fn -> Packages.verify(receipt,"all",output) end
    refute File.exists?(Path.join(output,"results.json"))
    refute File.exists?(Path.join(output,"commands"))
  end

  test "a recorded package pass requires all thirteen distinct graphs and unchanged source" do
    root = temporary()
    sources = Map.new(~w(sub snakepit snakebridge), fn name ->
      directory = Path.join(root, name)
      File.mkdir!(directory)
      File.write!(Path.join(directory, "owned.txt"), name)
      files = Files.inventory(directory)
      {name, %{"files" => files, "source_sha256" => Files.tree_hash(files)}}
    end)
    native = %{"target" => "x86_64-unknown-linux-gnu", "variant" => "full", "mode" => "source", "bundle" => nil}
    artifact = %{"schema" => "snake.packages.artifacts/1", "state" => "packaged_not_verified",
      "native" => native, "source_identities" => sources, "tools" => inputs()["tools"]}
    declared = Files.read_json(@graphs)
    digest = Files.sha("explicit validator fixture; never a package execution")
    fixture = %{"path" => "lib.rs", "mode" => "0o644", "bytes" => 0, "sha256" => digest}
    package = fn name -> %{"name" => name, "inventory" => [fixture],
      "archive" => %{"sha256" => digest}, "wheel" => %{"sha256" => digest}, "sdist_wheel" => %{"sha256" => digest}} end
    scope_fixture = %{"path" => "native_scope.py", "mode" => "0o644", "bytes" => 28,
      "sha256" => Files.sha("native scope validator input")}
    artifact = Map.merge(artifact, %{"graphs" => declared["graphs"], "consumer_fixtures" => [fixture, scope_fixture],
      "witnesses" => Enum.map(declared["witnesses"], &%{"name" => &1["name"], "artifact" => %{"sha256" => digest}}),
      "artifacts" => %{"hex" => Enum.map(declared["packages"]["hex"], &package.(&1["name"])),
        "cargo" => Enum.map(declared["packages"]["cargo"], package),
        "python" => Enum.map(declared["packages"]["python"], &package.(&1["name"]))}})
    path = Path.join(root, "artifacts.json")
    Files.write_json(path, artifact)
    digest = Files.sha(Files.read(path))
    graphs = ~w(neutral runtime-only direct independent both-providers pooled-independent remote-only external-service authoring cargo-local cargo-tls python-wheel python-sdist)
    result = %{"schema" => "snake.packages.results/1", "state" => "executed_passed", "selection" => "all",
      "artifacts_sha256" => digest, "native" => native,
      "tool_observations" => Enum.map(~w(cargo mix python), fn name ->
        %{"tool" => name, "identity" => artifact["tools"][name <> "_version"],
          "receipt" => validator_native_scope(artifact["tools"][name], ["--version"], name)}
      end),
      "results" => Enum.map(graphs, &%{"graph" => &1, "state" => "executed_passed"})}
    # Synthetic records exercise the validator only; this fixture executes no
    # package consumer and is never included as a positive detached graph.
    assert_raise ArgumentError, fn -> Packages.validate_result!(artifact, result, digest) end
    result = update_in(result["results"], fn rows ->
      Enum.map(rows, fn row ->
        graph = row["graph"]
        commands = if String.starts_with?(graph, "cargo-") do
          Enum.map(~w(build test), fn task -> validator_native_scope(artifact["tools"]["cargo"],
            [task, "--frozen"], graph <> "-" <> task) end) ++
            [validator_native_scope(artifact["tools"]["cargo"], ["metadata", "--frozen", "--format-version=1"], graph <> "-metadata")]
        else
          [validator_native_scope(artifact["tools"]["mix"], ["run", "validator-only.exs"], graph)]
        end
        Map.put(row, "evidence", %{"inputs" => Packages.graph_inputs!(artifact, graph),
          "commands" => commands, "observations" => validator_observation(graph)})
      end)
    end)
    assert :ok == Packages.validate_result!(artifact, result, digest)
    for changed <- [Map.put(result, "selection", "neutral"),
      Map.put(result, "artifacts_sha256", String.duplicate("0", 64)),
      Map.put(result, "results", tl(result["results"])),
      Map.put(result, "results", [Enum.at(result["results"], 1) | tl(result["results"])]),
      put_in(result, ["native", "target"], "aarch64-unknown-linux-gnu"),
      put_in(result, ["results", Access.at(0), "state"], "source_failed"),
      put_in(result, ["results", Access.at(0), "evidence", "commands"], []),
      put_in(result, ["results", Access.at(0), "evidence", "commands", Access.at(0), "helper_command", "owner_down_observed"], false),
      put_in(result, ["results", Access.at(0), "evidence", "commands", Access.at(0), "helper", "sha256"], Files.sha("different unreviewed helper")),
      put_in(result, ["results", Access.at(0), "evidence", "commands", Access.at(0), "ownership", "commands", Access.at(0), "retired"], false),
      put_in(result, ["results", Access.at(0), "evidence", "commands", Access.at(0), "ownership", "commands", Access.at(0), "target", "wait_observed"], false),
      put_in(result, ["results", Access.at(0), "evidence", "commands", Access.at(0), "ownership", "commands", Access.at(0), "target", "os_pid"], 2),
      put_in(result, ["results", Access.at(0), "evidence", "commands", Access.at(0), "clock_observation", "os_pid"], 5),
      put_in(result, ["results", Access.at(0), "evidence", "commands", Access.at(0), "clock_command", "output_sha256"], Files.sha("4 5000000\r\n")),
      put_in(result, ["results", Access.at(1), "evidence", "observations", "observations"], []),
      put_in(result, ["results", Access.at(0), "evidence", "inputs"], []),
      put_in(result, ["tool_observations", Access.at(0), "identity"], "different-selected-tool"),
      put_in(result, ["results", Access.at(9), "evidence", "commands", Access.at(0), "args"], ["--version"]),
      put_in(result, ["results", Access.at(10), "evidence", "observations"], validator_observation("cargo-local"))] do
      assert_raise ArgumentError, fn -> Packages.validate_result!(artifact, changed, digest) end
    end
    results = Path.join(root, "results.json")
    Files.write_json(results, result)
    assert %{"state" => "recorded_execution_verified", "worker_reexecuted" => false} =
      Packages.check_result(path, results, root)
    File.write!(Path.join(root, "sub/owned.txt"), "changed after worker execution")
    assert_raise ArgumentError, fn -> Packages.check_result(path, results, root) end
  end

  defp validator_command(id) do
    digest = Files.sha("validator fixture only")
    %{"state" => "exited", "exit" => 0, "root_exit_observed" => true, "output_complete" => true,
      "owner_down_observed" => true, "native_retirement_verified" => true,
      "executable_identity_verified" => true, "os_pid" => 1,
      "output_bytes" => 0, "output_sha256" => digest, "executable_sha256" => digest,
      "launcher_sha256" => digest, "command_id" => id}
  end
  defp validator_native_scope(program, args, id) do
    # A closed synthetic *validator input*. No tool, native process, package,
    # clock, Job or subreaper was executed to create this object. It is never
    # exported as a qualification observation or included in a real result.
    scope = Snakepit.Qualification.Packages.NativeScope
    root = Path.join(System.tmp_dir!(), "unused-native-scope-" <> id)
    python = Path.join(root, "unused-python")
    hash = Files.sha("validator fixture only")
    pin = fn path -> %{"path" => path, "sha256" => hash} end
    image = fn path -> Map.put(pin.(path), "pyvenv_cfg", nil) end
    artifact = fn path, bytes -> %{"path" => path, "bytes" => byte_size(bytes), "sha256" => Files.sha(bytes)} end
    helper = artifact.(Path.join(root, "native_scope.py"), "native scope validator input")
    input = %{"schema" => "snake.native-scope.command/1", "executable" => pin.(program),
      "python" => pin.(python), "args" => args, "cwd" => root, "environment" => %{},
      "timeout_ms" => 1000, "original_end_monotonic_ns" => 1_000_000_000,
      "stdout" => Path.join(root, "stdout"), "stderr" => Path.join(root, "stderr"),
      "receipt" => Path.join(root, "result.json")}
    input_pin = artifact.(Path.join(root, "input.json"), JSON.encode!(input))
    channel = %{"eof" => true, "reader_joined" => true, "limit" => 8_388_608,
      "retained_bytes" => 0, "observed_bytes" => 0, "output_limit" => false, "sha256" => Files.sha("")}
    {platform, native} = if match?({:win32, _}, :os.type()) do
      {"windows", %{"kind" => "windows_job", "active_processes" => 0, "total_processes" => 2,
        "terminated_processes" => 2, "assigned" => true, "original_scope_observed" => true}}
    else
      {"linux", %{"kind" => "linux_subreaper", "no_remaining_children" => true,
        "adopted_waits" => 0, "adopted_waits_sha256" => Files.sha(""), "original_scope_observed" => true}}
    end
    command = %{"ordinal" => 0, "executable" => program, "executable_sha256" => hash,
      "argv_sha256" => scope.argv_sha256([program | args]), "os_pid" => 2, "state" => "exited",
      "root_exit_observed" => true, "exit_code" => 0, "stdout" => channel, "stderr" => channel,
      "scope" => native, "retired" => true,
      "target" => %{"os_pid" => 3, "acquisition_sha256" => Files.sha("synthetic target acquisition validator input"),
        "wait_sha256" => Files.sha("synthetic target wait validator input"), "wait_observed" => true, "exit_code" => 0}}
    ownership = %{"schema" => "snakebridge.observer.python-owner/1", "owner_pid" => 1,
      "capacity" => 1, "original_timeout_ms" => 1000, "original_end_monotonic_ns" => 1_000_000_000,
      "logical_success" => true, "state" => "retired", "tools" => %{program => hash, python => hash},
      "images" => %{program => image.(program), python => image.(python)}, "bootstrap" => pin.(python),
      "commands" => [command]}
    owned_pin = artifact.(input["receipt"] <> ".ownership.json", JSON.encode!(ownership))
    result = %{"schema" => "snake.native-scope.result/1", "state" => "exited", "failure" => nil,
      "input_sha256" => input_pin["sha256"], "owner_pid" => 1, "python" => pin.(python),
      "original_timeout_ms" => 1000, "original_end_monotonic_ns" => 1_000_000_000,
      "ownership" => Map.take(owned_pin, ~w(path sha256)),
      "stdout" => artifact.(input["stdout"], ""), "stderr" => artifact.(input["stderr"], "")}
    outer = Map.merge(validator_command(id <> "-helper"), %{"program" => python, "launcher" => python,
      "args" => ["-I", "-S", "-B", helper["path"], input_pin["path"]], "cwd" => root,
      "environment" => %{}, "original_deadline_ms" => 10_000})
    clock_sample = "4 5000000\n"
    clock = Map.merge(outer, %{"command_id" => id <> "-clock", "os_pid" => 4,
      "output_bytes" => byte_size(clock_sample), "output_sha256" => Files.sha(clock_sample),
      "args" => ["-I", "-S", "-B", "-c",
        "import os,time;os.write(1,(str(os.getpid())+' '+str(time.monotonic_ns())+'\\n').encode('ascii'))"]})
    %{"schema" => "snake.packages.native-scope/1", "program" => program, "executable_sha256" => hash,
      "launcher" => program, "launcher_sha256" => hash, "args" => args, "cwd" => root,
      "environment" => %{}, "native_python_image" => image.(program),
      "python_program" => python, "python_program_sha256" => hash, "python_image" => image.(python),
      "helper" => helper, "input" => input_pin, "input_commitment" => input,
      "result" => result, "result_artifact" => artifact.(input["receipt"], JSON.encode!(result)),
      "ownership" => ownership, "ownership_artifact" => owned_pin,
      "clock_command" => clock, "clock_observation" => %{"os_pid" => 4, "monotonic_ns" => 5_000_000},
      "helper_command" => outer, "original_deadline_ms" => 10_000,
      "platform" => platform}
  end
  defp validator_observation("neutral"), do: %{"graph" => "neutral", "state" => "executed_passed", "invocation" => "completed"}
  defp validator_observation("remote-only"), do: %{"schema" => "sub.package-witness/1", "mode" => "remote-only",
    "qualification" => "actual-installed-consumer", "versions" => Map.new(~w(sub sub_core sub_host sub_agent sub_ind_core), &{&1, "0.2.0"}),
    "result" => %{"direct" => "executed-over-mtls", "local_artifacts" => "absent", "independent" => %{"fixture" => true}}}
  defp validator_observation(graph) when graph in ~w(cargo-local cargo-tls) do
    packages = Enum.map(~w(snakebridge-guest snakepit-guest snakepit-wire), &%{"name" => &1, "version" => "2.0.0"})
    %{"packages" => packages ++ if(graph == "cargo-tls", do: [%{"name" => "rustls", "version" => "validator-only"}], else: [])}
  end
  defp validator_observation(graph) when graph in ~w(python-wheel python-sdist), do:
    %{"graph" => "python", "results" => Enum.map(~w(neutral linked reflection), &%{"profile" => &1, "state" => "executed_passed", "process_exit" => 0})}
  defp validator_observation(graph) do
    rows = for language <- ~w(python rust) do
      base = %{"language" => language, "calls" => Enum.map(~w(copied retain borrow release stale close_scope), &%{"id" => &1})}
      case graph do
        "runtime-only" -> [%{"language" => language, "runtime_only" => true, "status" => "completed"}]
        "authoring" -> [%{"language" => language, "generated" => true, "plan_id" => Files.sha(language)}]
        "both-providers" -> Enum.map(~w(direct independent), &Map.put(base, "provider", &1))
        "pooled-independent" -> [Map.put(base, "provider", "independent"), Map.put(base, "provider", "independent"), Map.put(base, "via", "Runtime/Pool/Independent")]
        "external-service" -> [%{"observations" => Map.put(base, "no_sub", true),
          "conversation_cleanup" => %{"state" => "complete"}, "process_custody" => "external_owner"}]
        provider -> [Map.put(base, "provider", provider)]
      end
    end
    %{"schema" => "snakebridge.artifact-result/1", "graph" => graph, "status" => "passed", "observations" => List.flatten(rows)}
  end

  test "an actual nonzero child exit creates failed command evidence rather than a successful package result" do
    root = temporary(); script = Path.join(root,"failure.exs")
    File.write!(script,"IO.puts(\"CAUSAL_FAILURE_REACHED\")\nSystem.halt(17)\n")
    executable = System.find_executable("elixir") || raise("native Elixir host required")
    logs = Path.join(root,"logs")
    assert_raise ArgumentError,fn -> Command.run!(executable,[script],root,[],logs,10_000) end
    [record] = Path.wildcard(Path.join(logs,"*.json")) |> Enum.reject(fn path ->
      String.ends_with?(path,[".intent.json",".acquired.json",".pending.json",".owner-down.json"])
    end)
    evidence = Files.read_json(record)
    assert evidence["exit"] == 17
    assert evidence["state"] == "exited"
    assert evidence["cleanup"] == "process_exit_observed"
    assert evidence["output_complete"] and evidence["root_exit_observed"]
    down = Files.read_json(Path.rootname(record)<>".owner-down.json")
    assert down["owner_down_observed"]
    assert File.read!(Path.rootname(record)<>".log") =~ "CAUSAL_FAILURE_REACHED"
  end

  test "normal helper exit and claimed root exit cannot release unobserved original readers" do
    command = Snakepit.PackageChildDebtFixtureCommand
    root = temporary()
    helper = Path.join(root, "unresolved_helper.py")
    # Deliberately synthetic negative receipt. This tests the coordinator's
    # ownership join, never a real Cargo or native-positive qualification cell.
    File.write!(helper, """
    import hashlib, json, os, pathlib, sys
    assert sys.version_info >= (3, 13)
    raw = pathlib.Path(sys.argv[1]).read_bytes()
    config = json.loads(raw)
    result = {"schema": "snake.packages.command-result/1",
              "input_sha256": hashlib.sha256(raw).hexdigest(),
              "attempt": "0" * 32, "owner_pid": os.getpid(), "os_pid": 123,
              "acquisition_intent": config["receipt"] + ".acquisition-intent.json",
              "executable_sha256": hashlib.sha256(pathlib.Path(config["executable"]).read_bytes()).hexdigest(),
              "state": "deadline", "exit": 0, "failure": "TimeoutError",
              "elapsed_ms": 0, "original_timeout_ms": config["timeout_ms"],
              "descendant_cessation": "not_inferred",
              "root_exit_observed": True, "output_complete": False, "channels": None}
    with pathlib.Path(config["receipt"]).open("x", encoding="utf-8") as stream:
        json.dump(result, stream)
    """)
    python = System.get_env("SNAKE_PACKAGE_TEST_PYTHON") ||
      System.find_executable("python3.13") || System.find_executable("python") ||
      raise("actual Python 3.13 required")
    logs = Path.join(root, "logs")
    assert_raise ArgumentError, fn ->
      command.machine!(python, ["--version"], root, [], logs, python, helper, 10_000)
    end
    files = File.ls!(logs) |> Enum.sort()
    task = Task.async(fn ->
      try do
        command.run!(python, ["--version"], root, [], logs, 10_000)
        :unexpected_admission
      rescue
        ArgumentError -> :refused
      end
    end)
    assert Task.await(task, 10_000) == :refused
    assert Enum.sort(File.ls!(logs)) == files
  end

  test "caller loss retains the exact command Port until the original child exit and EOF" do
    command = Snakepit.PackageLateExitFixtureCommand
    lane = Snakepit.PackageLateExitFixtureCommandLane
    root = temporary()
    python = System.find_executable("python3.13") || System.find_executable("python.exe") ||
      raise("actual Python3.13 required")
    script = Path.join(root, "original.py")
    File.write!(script, """
    import socket, sys
    assert sys.version_info >= (3, 13)
    with socket.create_connection(('127.0.0.1', int(sys.argv[1])), 3) as peer:
        peer.settimeout(30)
        peer.sendall(b'ENTERED')
        assert peer.recv(1) == b'E'
    print('ORIGINAL_EXITING', flush=True)
    """)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: false])
    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)
    logs = Path.join(root, "logs")
    {caller, caller_down} = spawn_monitor(fn ->
      command.run!(python, ["-I", "-B", script, Integer.to_string(port)], root, [], logs, 20_000)
    end)
    {:ok, peer} = :gen_tcp.accept(listener, 5000)
    :gen_tcp.close(listener)
    on_exit(fn ->
      :gen_tcp.send(peer, "E")
      :gen_tcp.close(peer)
      if Process.alive?(caller), do: Process.exit(caller, :kill)
    end)
    assert {:ok, "ENTERED"} = :gen_tcp.recv(peer, 7, 5000)
    %{jobs: jobs} = :sys.get_state(Process.whereis(lane))
    [job] = Map.values(jobs)
    owner = job.worker
    owner_down = Process.monitor(owner)
    {:links, links} = Process.info(owner, :links)
    [original_port] = Enum.filter(links, &is_port/1)
    assert Port.info(original_port) != nil
    :erlang.trace(owner, true, [:receive, {:tracer, self()}])
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^caller_down, :process, ^caller, :killed}, 1000
    assert_receive {:trace, ^owner, :receive, {:DOWN, _, :process, ^caller, :killed}}, 1000
    :erlang.trace(owner, false, [:receive])
    assert_raise ArgumentError, fn -> command.run!(python, ["--version"], root, [], logs, 1000) end
    assert Process.alive?(owner) and Port.info(original_port) != nil
    assert :ok = :gen_tcp.send(peer, "E")
    assert_receive {:DOWN, ^owner_down, :process, ^owner, :normal}, 5000
    [record] = Path.wildcard(Path.join(logs, "*.json")) |> Enum.reject(fn path ->
      String.ends_with?(path, [".intent.json", ".acquired.json", ".pending.json", ".owner-down.json"])
    end)
    receipt = Files.read_json(record)
    assert receipt["state"] == "caller_down"
    assert receipt["exit"] == 0 and receipt["root_exit_observed"] and receipt["output_complete"]
    assert receipt["native_retirement_verified"]
    assert Port.info(original_port) == nil
  end
end
