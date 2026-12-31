defmodule Snakepit.PackageClosureTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.Packages
  alias Snakepit.Qualification.Packages.{Cargo, Command, Files, Hex, Generated, Native}
  @graphs Path.expand("../qualification/packages/graphs.json", __DIR__)

  defp temporary do
    path = Path.join(System.tmp_dir!(), "snake-package-#{System.unique_integer([:positive,:monotonic])}")
    File.mkdir!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  defp inputs do
    graph = Files.read_json(@graphs)
    sources = Map.new(~w(sub snakepit snakebridge), &{&1,%{"source_sha256"=>Files.tree_hash([]),"files"=>[],
      "manifest"=>%{"path"=>"/unused-source-manifest","bytes"=>0,"sha256"=>Files.sha("")},"mode_evidence"=>"fixture"}})
    graph = update_in(graph,["witnesses"],&Enum.map(&1,fn w -> Map.put(w,"sha256",Files.sha("fixture")) end))
    Map.merge(graph,%{"schema"=>"snake.packages.inputs/1", "sources"=>sources,
      "tools"=>Map.new(~w(cargo mix python cargo_version mix_version python_version hex_version), fn name ->
        {name, if(name=="hex_version",do: "2.8.0",else: "fixture-unused")}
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

  # Closed-inventory data only. These records never claim to be built packages
  # and are not passed to a real consumer without its separate byte checks.
  defp artifact_inventory(root) do
    input = inputs()
    file = %{"path"=>"fixture.ex","mode"=>"0o644","bytes"=>0,"sha256"=>Files.sha("")}
    sources = Map.new(input["sources"],fn {name,source} ->
      {name,source |> Map.put("files",[file]) |> Map.put("source_sha256",Files.tree_hash([file]))}
    end)
    artifacts = Map.new(input["packages"],fn {family,packages} ->
      {family,Enum.map(packages,fn p -> %{"name"=>if(is_binary(p),do: p,else: p["name"])} end)}
    end)
    %{"schema"=>"snake.packages.artifacts/1","state"=>"packaged_not_verified","root"=>root,
      "artifacts"=>artifacts,"input_sha256"=>Files.sha("fixture"),"source_identities"=>sources,
      "graphs"=>input["graphs"],"mode_evidence"=>"fixture",
      "source_roots"=>Enum.map(~w(sub snakepit snakebridge),&Path.join([root,"original",&1])),
      "staging_roots"=>Enum.map(~w(cargo-source hex-source python-source),&Path.join(root,&1)),
      "tools"=>input["tools"],"tool_observations"=>[],"native"=>input["native"],
      "witnesses"=>Enum.map(input["witnesses"],&Map.take(&1,["name"])),
      "host_inputs"=>input["host_inputs"],"generated"=>%{},"coordinator"=>%{},
      "runtime_requirements"=>%{},"runtime_wheels"=>[],"cargo_registry"=>[],"hex_home"=>[],
      "consumer_fixtures"=>[]}
  end

  test "detached verification rechecks every declared package, graph, witness and source exclusion" do
    original = artifact_inventory(temporary())
    assert :ok == Packages.validate_artifacts!(original)
    changed = [
      update_in(original,["graphs",Access.at(0),"packages"],fn _ -> [] end),
      put_in(original,["graphs",Access.at(0),"witness"],"bridge"),
      update_in(original,["artifacts","cargo"],&tl/1),
      update_in(original,["artifacts","python"],fn [first | _] -> [first,first] end),
      update_in(original,["witnesses"],&tl/1),
      put_in(original,["source_roots"],[]),
      put_in(original,["staging_roots"],[]),
      put_in(original,["source_identities","sub","files"],[]),
      put_in(original,["source_identities","sub","files",Access.at(0),"mode"],"0o777")
    ]
    for record <- changed do
      assert_raise ArgumentError,fn -> Packages.validate_artifacts!(record) end
    end
  end

  test "collecting a prior result requires all thirteen exact successes at the same artifact and native selection" do
    artifact = artifact_inventory(temporary())
    pin = Files.sha("exact recorded artifact")
    names = Enum.map(artifact["graphs"],& &1["name"]) ++ ~w(cargo-local cargo-tls python-wheel python-sdist)
    result = %{"schema"=>"snake.packages.results/1","state"=>"executed_passed","selection"=>"all",
      "artifacts_sha256"=>pin,"native"=>artifact["native"],"public_registry_publication"=>"not_performed",
      "results"=>Enum.map(names,&%{"graph"=>&1,"state"=>"executed_passed"})}
    assert :ok == Packages.validate_results!(artifact,result,pin)
    for altered <- [
      put_in(result,["artifacts_sha256"],Files.sha("other artifact")),
      put_in(result,["native","target"],"aarch64-unknown-linux-gnu"),
      put_in(result,["selection"],"remote-only"),
      update_in(result,["results"],&tl/1),
      put_in(result,["results",Access.at(0),"state"],"packaged_not_verified")
    ] do
      assert_raise ArgumentError,fn -> Packages.validate_results!(artifact,altered,pin) end
    end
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

  test "an override never hides a missing Hex requirement or incorrect optional flag" do
    package = %{"name"=>"snakebridge","version"=>"2.0.0","requirements"=>%{
      "snakepit"=>%{"requirement"=>"2.0.0","optional"=>false}}}
    metadata = %{"name"=>"snakebridge","app"=>"snakebridge","version"=>"2.0.0","licenses"=>["MIT"],
      "files"=>["README.md","LICENSE","lib/bridge.ex"],"requirements"=>%{
        "snakepit"=>%{"app"=>"snakepit","requirement"=>"2.0.0","optional"=>false}}}
    :ok = Hex.validate_metadata!(metadata,package,~w(snakepit snakebridge))
    for bad <- [Map.put(metadata,"requirements",%{}),put_in(metadata,["requirements","snakepit","optional"],true),
                put_in(metadata,["requirements","unselected_external"],%{"app"=>"unselected_external","requirement"=>"1.0.0","optional"=>false}),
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
    root = temporary(); source = Path.join(root,"original/sub"); File.mkdir_p!(source)
    receipt = Path.join(root,"artifacts.json")
    Files.write_json(receipt,artifact_inventory(root))
    output = Path.join(root,"results")
    assert_raise ArgumentError,~r/verification requires source-inaccessible/,fn -> Packages.verify(receipt,"all",output) end
    refute File.exists?(Path.join(output,"results.json"))
    refute File.exists?(Path.join(output,"commands"))
  end

  test "the machine command boundary keeps valid stdout separate from actual stderr" do
    root = temporary(); script = Path.join(root,"channels.exs")
    File.write!(script,"IO.puts(:stderr, \"compiler diagnostic\")\nIO.puts(\"{\\\"value\\\":17}\")\n")
    elixir = System.find_executable("elixir") || raise("native Elixir host required")
    python = System.find_executable("python3.13") || System.find_executable("python") || raise("Python3.13 required")
    helper = Path.expand("../qualification/packages/fixtures/capture_command.py",__DIR__)
    {stdout,receipt} = Command.machine!(elixir,[script],root,[],Path.join(root,"logs"),python,helper,30_000)
    assert Files.json(String.trim(stdout)) == %{"value"=>17}
    assert File.read!(receipt["channels"]["stderr"]["path"]) =~ "compiler diagnostic"
    refute stdout =~ "compiler diagnostic"
    assert receipt["root_exit_observed"]
    assert receipt["pipe_transports_closed"]
  end

  test "an actual nonzero child exit creates failed command evidence rather than a successful package result" do
    root = temporary(); script = Path.join(root,"failure.exs")
    File.write!(script,"IO.puts(\"CAUSAL_FAILURE_REACHED\")\nSystem.halt(17)\n")
    executable = System.find_executable("elixir") || raise("native Elixir host required")
    logs = Path.join(root,"logs")
    assert_raise ArgumentError,fn -> Command.run!(executable,[script],root,[],logs,10_000) end
    [record] = Path.wildcard(Path.join(logs,"*.json"))
    evidence = Files.read_json(record)
    assert evidence["exit"] == 17
    assert evidence["state"] == "exited"
    assert evidence["cleanup"] == "process_exit_observed"
    assert File.read!(Path.rootname(record)<>".log") =~ "CAUSAL_FAILURE_REACHED"
  end
end
