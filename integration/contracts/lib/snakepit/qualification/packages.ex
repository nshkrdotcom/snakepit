defmodule Snakepit.Qualification.Packages do
  @moduledoc """
  One prepublication coordinator for verified extracted Cargo, Hex and Python
  consumers. Preparation records actual commands; only artifact-only invocation
  witnesses may produce an executed pass. No registry is synthesized or published.
  """
  alias Snakepit.Qualification.Packages.{Files,NativeScope,Cargo,Hex,Python,Generated,Runner,Native}
  @repositories ~w(sub snakepit snakebridge)
  @schema "snake.packages.inputs/1"
  @graphs ~w(neutral runtime-only direct independent both-providers pooled-independent remote-only external-service authoring)
  @consumer_graphs @graphs ++ ~w(cargo-local cargo-tls python-wheel python-sdist)
  @targets ~w(x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu x86_64-pc-windows-msvc aarch64-pc-windows-msvc)
  @fixtures Path.expand("../../../qualification/packages", __DIR__)

  def inputs(repositories, configuration, output) do
    repositories=Files.checked_root!(repositories)
    if Enum.any?(@repositories,fn r -> String.starts_with?(Path.expand(output),Path.join(repositories,r)<>"/") end),
      do: Files.fail("inputs output must be outside its source hash domain")
    config=Files.read_json(configuration)
    Files.keys!(config,~w(tools external native host_inputs source_manifests))
    config=Map.update!(config,"native",&Map.update!(&1,"bundle",fn bundle -> Native.pin_bundle!(bundle) end))
    Files.keys!(config["source_manifests"], @repositories)
    graph=Files.read_json(Path.join(@fixtures,"graphs.json"))
    graphs = Enum.map(graph["graphs"], fn g ->
      if g["native_mode"] == "source", do: Map.put(g,"native_mode",config["native"]["mode"]), else: g
    end)
    sources=Map.new(@repositories,fn name ->
      pin = config["source_manifests"][name]
      Files.keys!(pin, ~w(path sha256))
      bytes = Files.read(pin["path"])
      unless Path.type(pin["path"]) == :absolute and Files.digest?(pin["sha256"]) and Files.sha(bytes) == pin["sha256"], do: Files.fail("source manifest pin mismatch")
      manifest = Files.json(bytes)
      unless manifest["schema"] == "snake.foundation.source/1" and manifest["repository"] == name,
        do: Files.fail("wrong source manifest owner/schema")
      entries = Enum.map(manifest["target"], &Map.take(&1, ~w(path mode bytes sha256)))
      unless Files.tree_hash(entries) == manifest["target_source_sha256"], do: Files.fail("source manifest identity mismatch")
      Files.verify_source!(Path.join(repositories,name), entries)
      {name,%{"source_sha256"=>Files.tree_hash(entries),"files"=>entries,
        "manifest"=>Files.artifact(pin["path"]),"mode_evidence"=>Files.mode_evidence()}}
    end)
    witnesses=Enum.map(graph["witnesses"],fn w ->
      path=Files.within!(Path.join(repositories,w["repository"]),w["source"])
      Map.put(w,"sha256",Files.sha(Files.read(path)))
    end)
    external=config["external"]
    external=Enum.reduce(~w(cargo_registry hex_home),external,fn k,acc ->
      Map.update!(acc,k,fn root -> %{"path"=>Files.checked_root!(root),"inventory"=>Files.inventory(root)} end)
    end)
    external=Enum.reduce(~w(wheels runtime_wheels),external,fn k,acc -> Map.update!(acc,k,&Enum.map(&1,fn p->Files.artifact(p) end)) end)
    external=Enum.reduce(~w(build_requirements runtime_requirements),external,fn k,acc -> Map.update!(acc,k,&Files.artifact/1) end)
    data=Map.merge(Map.delete(config,"source_manifests"),%{"schema"=>@schema,"sources"=>sources,"packages"=>graph["packages"],
      "graphs"=>graphs,"witnesses"=>witnesses,"external"=>external,"host_inputs"=>Files.artifact(config["host_inputs"])})
    validate_inputs!(data)
    Files.write_json(output,data)
    data
  end

  def validate_inputs!(i) do
    Files.keys!(i,~w(schema sources tools external native host_inputs packages graphs witnesses))
    unless i["schema"]==@schema and Enum.sort(Map.keys(i["sources"]))==Enum.sort(@repositories),do: Files.fail("package source identity set mismatch")
    for {_,s}<-i["sources"] do
      Files.keys!(s,~w(source_sha256 files manifest mode_evidence))
      paths = Enum.map(s["files"], & &1["path"])
      Files.unique!(paths)
      unless length(paths) <= 20_000 and paths == Enum.sort(paths), do: Files.fail("unbounded/unsorted source inventory")
      Enum.each(s["files"], fn entry ->
        Files.keys!(entry, ~w(path mode bytes sha256))
        unless entry["mode"] in ~w(0o644 0o755) and is_integer(entry["bytes"]) and entry["bytes"] in 0..134_217_728 and Files.digest?(entry["sha256"]),
          do: Files.fail("invalid source file identity")
      end)
      if Enum.sum(Enum.map(s["files"], & &1["bytes"])) > 1_073_741_824, do: Files.fail("source inventory exceeds byte bound")
      unless Files.digest?(s["source_sha256"]) and Files.tree_hash(s["files"])==s["source_sha256"],do: Files.fail("invalid package source inventory")
    end
    Files.keys!(i["tools"],~w(cargo mix python cargo_version mix_version python_version hex_version))
    unless i["tools"]["hex_version"]=="2.8.0",do: Files.fail("unapproved Hex adapter version")
    for name <- ~w(cargo mix python) do
      unless is_binary(i["tools"][name]) and Path.type(i["tools"][name]) == :absolute and
          is_binary(i["tools"][name <> "_version"]) and byte_size(i["tools"][name <> "_version"]) in 1..4096,
        do: Files.fail("selected package tools require absolute routes and bounded actual version identities")
    end
    Files.keys!(i["native"],~w(target variant mode bundle))
    unless i["native"]["target"] in @targets and i["native"]["variant"] in ~w(full lean) and i["native"]["mode"] in ~w(source prebuilt),
      do: Files.fail("native target/variant/mode mismatch")
    Native.validate_pin!(i["native"]["bundle"],i["native"]["mode"])
    Files.keys!(i["packages"],~w(hex cargo python))
    unless length(i["packages"]["hex"])==16 and length(i["packages"]["python"])==2 and
      Enum.sort(i["packages"]["cargo"])== ~w(snakebridge-guest snakepit-guest snakepit-wire),do: Files.fail("package inventory incomplete")
    unless Enum.sort(Enum.map(i["graphs"],& &1["name"]))==Enum.sort(@graphs),do: Files.fail("required detached graph missing")
    names=Enum.map(i["packages"]["hex"],& &1["name"])
    unless length(Enum.uniq(names))==16,do: Files.fail("duplicate package ownership")
    for p<-i["packages"]["hex"] do
      Files.keys!(p,~w(name repository source version requirements extra_sources))
      unless p["repository"] in @repositories and p["version"]==if(p["repository"]=="sub",do: "0.2.0",else: "2.0.0"),do: Files.fail("coordinated package version mismatch")
      Files.safe!(p["source"])
      for {name,r}<-p["requirements"], name in names do
        expected=if String.starts_with?(name,"sub"),do: "0.2.0",else: "2.0.0"
        unless r["requirement"] in [expected, "== " <> expected] and is_boolean(r["optional"]),do: Files.fail("nonexact internal package requirement")
      end
    end
    for graph<-i["graphs"] do
      Files.keys!(graph,~w(name packages native_mode witness args))
      unless graph["native_mode"] in ~w(source prebuilt none) and Enum.all?(graph["packages"],&(&1 in names)),do: Files.fail("invalid package graph")
    end
    Files.keys!(i["external"],~w(cargo_registry hex_home wheels runtime_wheels build_requirements runtime_requirements))
    declared = Files.read_json(Path.join(@fixtures,"graphs.json"))
    expected_graphs = Enum.map(declared["graphs"], fn g ->
      if g["native_mode"] == "source", do: Map.put(g,"native_mode",i["native"]["mode"]), else: g
    end)
    unless i["packages"] == declared["packages"] and i["graphs"] == expected_graphs,
      do: Files.fail("package/consumer graph differs from authoritative closed inventory")
    unless Enum.map(i["witnesses"], &Map.delete(&1,"sha256")) == declared["witnesses"] and
      Enum.all?(i["witnesses"], &Files.digest?(&1["sha256"])), do: Files.fail("witness owner or identity differs")
    :ok
  end

  defp environment(output) do
    [{"CARGO_HOME",Path.join(output,"cargo-home")},{"CARGO_NET_OFFLINE","true"},{"HEX_HOME",Path.join(output,"hex-home")},
      {"HEX_OFFLINE","1"},{"PYTHONPATH",nil},{"PYTHONHOME",nil},{"PYTHONDONTWRITEBYTECODE","1"},
      {"MIX_DEPS_PATH",nil},{"MIX_BUILD_PATH",nil},{"ERL_LIBS",nil},{"RUSTFLAGS",nil},{"CARGO_ENCODED_RUSTFLAGS",nil}]
  end

  defp prepare_external!(i,output) do
    for {key,dest} <- [{"cargo_registry",Path.join(output,"cargo-home/registry")},{"hex_home",Path.join(output,"hex-home")}] do
      source=i["external"][key]
      Files.verify_inventory!(source["path"],source["inventory"])
      if Enum.any?(source["inventory"],fn f->String.contains?(String.downcase(f["path"]),["credentials","api_key","oauth"]) end),
        do: Files.fail("dependency cache contains credentials")
      if key == "hex_home" and Enum.any?(source["inventory"], fn f ->
        hd(String.split(f["path"],"/")) not in ~w(cache.ets registry.ets packages)
      end), do: Files.fail("Hex cache export permits only package/registry cache data, not account configuration")
      Files.copy_tree!(source["path"],dest)
    end
    for key<-~w(build_requirements runtime_requirements),do: Files.verify_artifact!(i["external"][key])
    for a<-i["external"]["wheels"]++i["external"]["runtime_wheels"],do: Files.verify_artifact!(a)
  end

  defp versions!(ctx,required,selection \\ ~w(cargo mix python)) do
    Enum.map(selection,fn tool ->
      {out,r}=NativeScope.run!(ctx,ctx.tools[tool],["--version"],ctx.output,ctx.env,30_000)
      unless String.trim(out)==required[tool<>"_version"],do: Files.fail("actual #{tool} version differs from pinned tool identity")
      %{ "tool"=>tool,"identity"=>String.trim(out),"receipt"=>r }
    end)
  end

  def prepare(repositories, inputs_path, output) do
    i=Files.read_json(inputs_path);validate_inputs!(i)
    repositories=Files.checked_root!(repositories);Files.fresh!(output)
    ctx=%{repositories: repositories,output: output,sources: i["sources"],tools: i["tools"],env: environment(output),logs: Path.join(output,"commands"),
      fixtures: Path.join(@fixtures,"fixtures"),external_wheels: i["external"]["wheels"],runtime_wheels: i["external"]["runtime_wheels"],
      build_requirements: i["external"]["build_requirements"]["path"],runtime_requirements: i["external"]["runtime_requirements"]["path"]}
    try do
      for name<-@repositories do
        Files.verify_artifact!(i["sources"][name]["manifest"])
        Files.verify_source!(Path.join(repositories,name),i["sources"][name]["files"])
      end
      prepare_external!(i,output)
      tools=versions!(ctx,i["tools"])
      ctx = Map.put(ctx,:native_bundle,Native.materialize!(i["native"]["bundle"],output))
      artifacts=%{"cargo"=>Cargo.prepare(ctx,i["packages"]["cargo"]),"hex"=>Hex.prepare(ctx,i["packages"]["hex"]),
        "python"=>Python.prepare(ctx,i["packages"]["python"])}
      generated = Generated.prepare!(i["host_inputs"], output)
      runner = Runner.prepare!(ctx)
      witnesses=Enum.map(i["witnesses"],fn w ->
        source=Files.within!(Path.join(repositories,w["repository"]),w["source"])
        bytes=Files.read(source)
        unless Files.sha(bytes)==w["sha256"],do: Files.fail("package witness changed")
        dest=Path.join([output,"witnesses",w["name"]<>Path.extname(source)]);File.mkdir_p!(Path.dirname(dest));File.write!(dest,bytes)
        %{"name"=>w["name"],"artifact"=>Files.artifact(dest)}
      end)
      # Verification consumes an exported capsule. All inputs needed by a child
      # consumer are copied and pinned, including the real external wheel hashes.
      runtime_requirements=Path.join(output,"runtime-requirements.txt")
      File.cp!(ctx.runtime_requirements,runtime_requirements)
      runtime_wheels=Enum.map(ctx.runtime_wheels,fn a ->
        dest=Path.join([output,"runtime-wheels",Path.basename(a["path"])]);File.mkdir_p!(Path.dirname(dest));File.cp!(a["path"],dest);Files.artifact(dest)
      end)
      Files.verify_artifact!(i["host_inputs"])
      for name<-@repositories do
        Files.verify_source!(Path.join(repositories,name),i["sources"][name]["files"])
      end
      receipt=%{"schema"=>"snake.packages.artifacts/1","state"=>"packaged_not_verified","root"=>output,"artifacts"=>artifacts,
        "input_sha256"=>Files.sha(Files.read(inputs_path)),"source_identities"=>i["sources"],"graphs"=>i["graphs"],
        "mode_evidence"=>Files.mode_evidence(),
        "source_roots"=>Enum.map(@repositories,&Path.join(repositories,&1)),
        "staging_roots"=>Enum.map(~w(cargo-source hex-source python-source),&Path.join(output,&1)),
        "tools"=>i["tools"],"tool_observations"=>tools,"native"=>i["native"],"witnesses"=>witnesses,
        "host_inputs"=>i["host_inputs"],"generated"=>generated,"coordinator"=>runner,
        "runtime_requirements"=>Files.artifact(runtime_requirements),"runtime_wheels"=>runtime_wheels,
        "cargo_registry"=>Files.inventory(Path.join(output,"cargo-home/registry")),"hex_home"=>Files.inventory(Path.join(output,"hex-home"))}
      Files.copy_tree!(ctx.fixtures,Path.join(output,"consumer-fixtures"))
      receipt=Map.put(receipt,"consumer_fixtures",Files.inventory(Path.join(output,"consumer-fixtures")))
      Files.write_json(Path.join(output,"artifacts.json"),receipt)
      receipt
    rescue
      e ->
        Files.write_json(Path.join(output,"preparation-failure.json"),%{"state"=>"executed_failed","error"=>Exception.message(e),"qualified"=>false})
        reraise e,__STACKTRACE__
    end
  end

  def export(artifact_file, output) do
    record = Files.read_json(artifact_file)
    unless record["schema"] == "snake.packages.artifacts/1", do: Files.fail("invalid artifact export")
    source = record["root"]
    Files.fresh!(output)
    # Only verified package bytes/extractions, fixtures and prepared external
    # dependencies enter this capsule. Authoritative/staging sources do not.
    export_value(record["artifacts"], source, output)
    export_value(record["witnesses"], source, output)
    export_value(record["runtime_requirements"], source, output)
    export_value(record["runtime_wheels"], source, output)
    export_value(record["generated"], source, output)
    export_value(record["coordinator"], source, output)
    for path <- ~w(consumer-fixtures cargo-home/registry hex-home) do
      Files.copy_tree!(Path.join(source,path),Path.join(output,path))
    end
    File.cp!(artifact_file,Path.join(output,"artifacts.json"))
    %{"schema" => "snake.packages.capsule/1", "state" => "exported_not_verified",
      "path" => output, "artifacts_sha256" => Files.sha(Files.read(artifact_file))}
  end

  defp export_value(m, source, dest) when is_map(m) do
    cond do
      Map.has_key?(m,"path") and Map.has_key?(m,"sha256") and Map.has_key?(m,"bytes") ->
        Files.verify_artifact!(m)
        relative = Path.relative_to(m["path"], source) |> Files.safe!()
        path = Files.within!(dest,relative); File.mkdir_p!(Path.dirname(path))
        unless File.exists?(path), do: File.cp!(m["path"],path)
      Map.has_key?(m,"root") and Map.has_key?(m,"inventory") ->
        Files.verify_inventory!(m["root"],m["inventory"])
        relative = Path.relative_to(m["root"],source) |> Files.safe!()
        target = Files.within!(dest,relative)
        unless File.exists?(target), do: Files.copy_tree!(m["root"],target)
        Enum.each(Map.delete(m,"inventory"),fn {_k,v} -> export_value(v,source,dest) end)
      true -> Enum.each(m,fn {_k,v} -> export_value(v,source,dest) end)
    end
  end
  defp export_value(xs, source, dest) when is_list(xs), do: Enum.each(xs,&export_value(&1,source,dest))
  defp export_value(_,_,_), do: :ok

  defp rebase(value,old,new) when is_binary(value) do
    if value==old or String.starts_with?(value,old<>"/"),do: new<>String.replace_prefix(value,old,""),else: value
  end
  defp rebase(value,old,new) when is_list(value),do: Enum.map(value,&rebase(&1,old,new))
  defp rebase(value,old,new) when is_map(value),do: Map.new(value,fn {k,v}->{k,rebase(v,old,new)} end)
  defp rebase(value,_,_),do: value

  @doc "Read-only artifact source gate used by later frozen FFI case consumers."
  def verified_cargo_artifacts!(artifact_file, results_file) do
    original = Files.read_json(artifact_file)
    result = Files.read_json(results_file)
    validate_result!(original, result, Files.sha(Files.read(artifact_file)))
    for path <- original["source_roots"] ++ original["staging_roots"] do
      if File.exists?(path), do: Files.fail("source still accessible to artifact consumer")
    end
    record = rebase(original, original["root"], Path.dirname(Path.expand(artifact_file)))
    artifacts = record["artifacts"]["cargo"]
    unless Enum.sort(Enum.map(artifacts, & &1["name"])) == ~w(snakebridge-guest snakepit-guest snakepit-wire),
      do: Files.fail("unexpected SDK patch set")
    for artifact <- artifacts do
      Files.verify_artifact!(artifact["archive"])
      Files.verify_artifact!(artifact["workspace_lock"])
      Files.verify_inventory!(artifact["root"], artifact["inventory"])
    end
    artifacts
  end

  @doc "Validate one complete worker result without interpreting package creation as execution."
  def validate_result!(artifacts, result, artifact_hash) do
    unless artifacts["schema"] == "snake.packages.artifacts/1" and
      artifacts["state"] == "packaged_not_verified" and
      result["schema"] == "snake.packages.results/1" and result["state"] == "executed_passed" and
      result["selection"] == "all" and result["artifacts_sha256"] == artifact_hash and
      result["native"] == artifacts["native"] and is_list(result["results"]) and
      length(result["results"]) == length(@consumer_graphs) and
      Enum.sort(Enum.map(result["results"], & &1["graph"])) == Enum.sort(@consumer_graphs) and
      Enum.all?(result["results"], &(&1["state"] == "executed_passed")),
      do: Files.fail("incomplete, stale or mismatched detached-package execution evidence")
    tools = result["tool_observations"]
    unless is_list(tools) and length(tools) == 3 and
        Enum.sort(Enum.map(tools, & &1["tool"])) == ~w(cargo mix python),
      do: Files.fail("complete detached verification requires actual Cargo, Mix and Python observations")
    Enum.each(tools, fn observation ->
      Files.keys!(observation, ~w(tool identity receipt))
      tool = observation["tool"]
      receipt = observation["receipt"]
      validate_command!(receipt)
      validate_tool_source!(receipt, artifacts)
      unless receipt["schema"] == "snake.packages.native-scope/1" and
          observation["identity"] == artifacts["tools"][tool <> "_version"] and
          receipt["program"] == artifacts["tools"][tool] and receipt["args"] == ["--version"],
        do: Files.fail("detached tool observation differs from its selected tool route/version")
    end)
    Enum.each(result["results"], fn row ->
      evidence = row["evidence"]
      Files.keys!(evidence, ~w(inputs commands observations))
      command_count = if row["graph"] in ~w(cargo-local cargo-tls), do: 3, else: 1
      unless evidence["inputs"] == graph_inputs!(artifacts, row["graph"]) and
          is_list(evidence["commands"]) and length(evidence["commands"]) == command_count,
        do: Files.fail("detached graph lacks its exact artifact/witness inputs and executed commands")
      Enum.each(evidence["commands"], &validate_command!/1)
      Enum.each(evidence["commands"], &validate_tool_source!(&1, artifacts))
      unless Enum.all?(evidence["commands"], &(&1["schema"] == "snake.packages.native-scope/1")),
        do: Files.fail("detached graph command lacks its original native subtree retirement")
      case row["graph"] do
        name when name in ["python-wheel", "python-sdist"] -> Python.validate_witness!(evidence["observations"])
        name when name in @graphs -> Hex.validate_witness!(evidence["observations"], name)
        _ ->
          [build, test, metadata] = evidence["commands"]
          unless build["program"] == artifacts["tools"]["cargo"] and build["args"] == ["build", "--frozen"] and
              test["program"] == artifacts["tools"]["cargo"] and test["args"] == ["test", "--frozen"] and
              metadata["program"] == artifacts["tools"]["cargo"] and
              metadata["args"] == ["metadata", "--frozen", "--format-version=1"] and
              metadata["schema"] == "snake.packages.native-scope/1",
            do: Files.fail("Cargo graph lacks its actual frozen build/test and separate-channel metadata commands")
          Cargo.validate_observation!(evidence["observations"], row["graph"] == "cargo-tls")
      end
    end)
    :ok
  end

  @doc false
  def evidence(ctx, graph, commands, observations), do:
    %{"inputs" => graph_inputs!(ctx.artifact_record, graph), "commands" => commands, "observations" => observations}

  # Path-free commitments survive an actual capsule transfer while retaining
  # every selected package and source-owned witness identity. A graph label and
  # successful outer exit alone cannot manufacture the missing consumer evidence.
  @doc false
  def graph_inputs!(record, graph) do
    {kind, names, witness, fixture} = cond do
      graph in @graphs ->
        entry = Enum.find(record["graphs"], &(&1["name"] == graph)) || Files.fail("missing declared graph")
        {"hex", entry["packages"], entry["witness"], nil}
      graph in ["cargo-local", "cargo-tls"] -> {"cargo", ~w(snakebridge-guest snakepit-guest snakepit-wire), nil, "lib.rs"}
      graph in ["python-wheel", "python-sdist"] -> {"python", ~w(snakebridge-guest snakepit-guest), "python", nil}
      true -> Files.fail("unknown detached graph")
    end
    pins = Enum.map(names, fn name ->
      package = Enum.find(record["artifacts"][kind], &(&1["name"] == name)) || Files.fail("missing graph artifact")
      field = if kind == "python", do: if(graph == "python-sdist", do: "sdist_wheel", else: "wheel"), else: "archive"
      %{"kind" => kind, "name" => name, "artifact_sha256" => package[field]["sha256"],
        "source_sha256" => Files.tree_hash(package["inventory"])}
    end)
    witness_pins = if witness do
      names = if witness == "bridge", do: [witness, "bridge-public-slice"], else: [witness]
      Enum.map(names, fn name ->
        item = Enum.find(record["witnesses"], &(&1["name"] == name)) || Files.fail("missing pinned graph witness")
        %{"kind" => "witness", "name" => name, "artifact_sha256" => item["artifact"]["sha256"]}
      end)
    else
      item = Enum.find(record["consumer_fixtures"], &(&1["path"] == fixture)) || Files.fail("missing pinned consumer fixture")
      [%{"kind" => "fixture", "name" => fixture, "artifact_sha256" => item["sha256"]}]
    end
    tool = Enum.find(record["consumer_fixtures"], &(&1["path"] == "native_scope.py")) ||
      Files.fail("original native scope tool source missing from the exported fixture inventory")
    tool_pin = %{"kind" => "tool_source", "name" => "native_scope.py", "artifact_sha256" => tool["sha256"]}
    Enum.sort_by(pins ++ witness_pins ++ [tool_pin], &{&1["kind"], &1["name"]})
  end

  defp validate_tool_source!(command, artifacts) do
    tool = Enum.find(artifacts["consumer_fixtures"], &(&1["path"] == "native_scope.py")) ||
      Files.fail("original native scope source not present in the artifact capsule")
    unless command["schema"] == "snake.packages.native-scope/1" and
        command["helper"]["sha256"] == tool["sha256"] and command["helper"]["bytes"] == tool["bytes"],
      do: Files.fail("native scope command used different tool source from the exported capsule")
    :ok
  end

  @doc false
  def validate_command!(%{"schema" => "snake.packages.native-scope/1"} = command) do
    :ok = NativeScope.validate_receipt!(command)
    unless NativeScope.succeeded?(command), do: Files.fail("native command subtree has no successful original result")
    :ok
  rescue
    _ -> Files.fail("invalid original native command subtree evidence")
  end
  def validate_command!(%{"schema" => "snake.packages.command-result/1"} = command) do
    validate_command!(command["helper_command"])
    unless command["state"] == "exited" and command["exit"] == 0 and command["root_exit_observed"] == true and command["output_complete"] == true and
        is_integer(command["os_pid"]) and command["os_pid"] > 0 and
        command["owner_pid"] == command["helper_command"]["os_pid"] and
        Files.digest?(command["input_sha256"]) and Files.digest?(command["executable_sha256"]) and
        is_binary(command["selected_program"]) and Files.digest?(command["selected_program_sha256"]) and
        is_binary(command["launcher"]) and command["launcher_sha256"] == command["executable_sha256"] and
        Files.digest?(command["helper_sha256"]), do: Files.fail("original machine child retirement evidence missing")
    if image = command["native_python_image"] do
      :ok = Snakepit.Qualification.Packages.PythonImage.validate!(image)
      unless image["path"] == command["launcher"] and image["sha256"] == command["launcher_sha256"],
        do: Files.fail("machine child Python image identity does not join its native executable")
    end
    Files.keys!(command["channels"], ~w(stdout stderr))
    for {_, pin} <- command["channels"] do
      Files.keys!(pin, ~w(path bytes sha256))
      unless is_binary(pin["path"]) and is_integer(pin["bytes"]) and pin["bytes"] in 0..8_388_608 and
          Files.digest?(pin["sha256"]), do: Files.fail("invalid retained machine channel")
    end
    :ok
  end
  def validate_command!(command) when is_map(command) do
    unless command["state"] == "exited" and command["exit"] == 0 and command["root_exit_observed"] == true and
        command["output_complete"] == true and command["owner_down_observed"] == true and
        command["native_retirement_verified"] == true and command["executable_identity_verified"] == true and
        is_integer(command["os_pid"]) and command["os_pid"] > 0 and
        is_integer(command["output_bytes"]) and command["output_bytes"] in 0..8_388_608 and
        Files.digest?(command["output_sha256"]) and Files.digest?(command["executable_sha256"]) and
        Files.digest?(command["launcher_sha256"]) and is_binary(command["command_id"]),
      do: Files.fail("original command acquisition/exit/EOF/worker retirement evidence missing")
    :ok
  end
  def validate_command!(_), do: Files.fail("actual command receipt required")

  @doc "Join a retained artifact-worker result to unchanged current source; this does not rerun the worker."
  def check_result(artifact_file, result_file, repositories) do
    artifacts = Files.read_json(artifact_file)
    result = Files.read_json(result_file)
    artifact_hash = Files.sha(Files.read(artifact_file))
    validate_result!(artifacts, result, artifact_hash)
    repositories = Files.checked_root!(repositories)
    Files.keys!(artifacts["source_identities"], @repositories)
    sources = Map.new(@repositories, fn repository ->
      source = artifacts["source_identities"][repository]
      unless Files.tree_hash(source["files"]) == source["source_sha256"],
        do: Files.fail("recorded package source identity is inconsistent")
      Files.verify_source!(Path.join(repositories, repository), source["files"])
      {repository, source["source_sha256"]}
    end)
    %{"schema" => "snake.packages.result-check/1", "state" => "recorded_execution_verified",
      "artifacts_sha256" => artifact_hash, "results_sha256" => Files.sha(Files.read(result_file)),
      "source_identities" => sources, "graphs" => @consumer_graphs,
      "worker_reexecuted" => false, "public_registry_publication" => "not_performed"}
  end

  def verify(artifact_file,graph_name,output,host_inputs \\ nil) do
    original=Files.read_json(artifact_file)
    unless original["schema"]=="snake.packages.artifacts/1" and original["state"]=="packaged_not_verified",do: Files.fail("invalid preparation receipt")
    capsule=Path.dirname(Path.expand(artifact_file));Files.fresh!(output)
    for path<-original["source_roots"]++original["staging_roots"] do
      if File.exists?(path),do: Files.fail("verification requires source-inaccessible artifact worker: #{path}")
    end
    a=rebase(original,original["root"],capsule)
    Files.verify_inventory!(a["coordinator"]["root"],a["coordinator"]["inventory"])
    for path<-~w(cargo-source hex-source python-source),do: if(File.exists?(Path.join(capsule,path)),do: Files.fail("staging source present in artifact capsule"))
    Files.verify_inventory!(Path.join(capsule,"consumer-fixtures"),a["consumer_fixtures"])
    Files.verify_inventory!(Path.join(capsule,"cargo-home/registry"),a["cargo_registry"])
    Files.verify_inventory!(Path.join(capsule,"hex-home"),a["hex_home"])
    Files.verify_artifact!(a["runtime_requirements"])
    host_inputs=host_inputs||a["host_inputs"]["path"]
    unless Files.sha(Files.read(host_inputs))==a["host_inputs"]["sha256"],do: Files.fail("host inputs pin differs from prepared capsule")
    Enum.each(a["generated"]["artifacts"], &Files.verify_artifact!/1)
    Files.verify_artifact!(a["generated"]["input"])
    prepared_host_inputs = Files.read_json(a["generated"]["input"]["path"])
      |> rebase(original["root"], capsule)
    effective_host_inputs = Path.join(output, "host-inputs.json")
    Files.write_json(effective_host_inputs, prepared_host_inputs)
    ctx=%{output: output,native: a["native"],tools: a["tools"],env: environment(capsule),logs: Path.join(output,"commands"), artifact_record: a,
      fixtures: Path.join(capsule,"consumer-fixtures"),witnesses: a["witnesses"],host_inputs: effective_host_inputs,
      runtime_requirements: a["runtime_requirements"]["path"],runtime_wheels: a["runtime_wheels"]}
    selected=if graph_name=="all",do: @graphs,else: [graph_name]
    unless Enum.all?(selected,&(&1 in @graphs)),do: Files.fail("unknown graph")
    try do
      tools = versions!(ctx,a["tools"], if(graph_name == "all", do: ~w(cargo mix python), else: ["mix"]))
      results=Enum.map(selected,fn name ->
        graph=Enum.find(a["graphs"],&(&1["name"]==name))||Files.fail("required graph missing from artifact record")
        Hex.verify(ctx,a["artifacts"]["hex"],graph)
      end)
      results=if graph_name=="all",do: results++[Cargo.verify(ctx,a["artifacts"]["cargo"],false),Cargo.verify(ctx,a["artifacts"]["cargo"],true),
        Python.verify(ctx,a["artifacts"]["python"],false),Python.verify(ctx,a["artifacts"]["python"],true)],else: results
      record=%{"schema"=>"snake.packages.results/1","state"=>"executed_passed","selection"=>graph_name,
        "artifacts_sha256"=>Files.sha(Files.read(artifact_file)),"native"=>a["native"],"results"=>results,
        "tool_observations" => tools,
        "public_registry_publication"=>"not_performed"}
      Files.write_json(Path.join(output,"results.json"),record);record
    rescue
      e ->
        Files.write_json(Path.join(output,"failure.json"),%{"state"=>"executed_failed","error"=>Exception.message(e),"qualified"=>false})
        reraise e,__STACKTRACE__
    end
  end
end
