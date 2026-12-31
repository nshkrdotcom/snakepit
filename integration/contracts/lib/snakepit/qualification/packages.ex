defmodule Snakepit.Qualification.Packages do
  @moduledoc """
  One prepublication coordinator for verified extracted Cargo, Hex and Python
  consumers. Preparation records actual commands; only artifact-only invocation
  witnesses may produce an executed pass. No registry is synthesized or published.
  """
  alias Snakepit.Qualification.Packages.{Files,Command,Cargo,Hex,Python,Generated,Runner,Native}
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
      {out,r}=Command.run!(ctx.tools[tool],["--version"],ctx.output,ctx.env,ctx.logs,30_000)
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
    :ok
  end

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
    ctx=%{output: output,native: a["native"],tools: a["tools"],env: environment(capsule),logs: Path.join(output,"commands"),
      fixtures: Path.join(capsule,"consumer-fixtures"),witnesses: a["witnesses"],host_inputs: effective_host_inputs,
      runtime_requirements: a["runtime_requirements"]["path"],runtime_wheels: a["runtime_wheels"]}
    selected=if graph_name=="all",do: @graphs,else: [graph_name]
    unless Enum.all?(selected,&(&1 in @graphs)),do: Files.fail("unknown graph")
    versions!(ctx,a["tools"], if(graph_name == "all", do: ~w(cargo mix python), else: ["mix"]))
    try do
      results=Enum.map(selected,fn name ->
        graph=Enum.find(a["graphs"],&(&1["name"]==name))||Files.fail("required graph missing from artifact record")
        Hex.verify(ctx,a["artifacts"]["hex"],graph)
      end)
      results=if graph_name=="all",do: results++[Cargo.verify(ctx,a["artifacts"]["cargo"],false),Cargo.verify(ctx,a["artifacts"]["cargo"],true),
        Python.verify(ctx,a["artifacts"]["python"],false),Python.verify(ctx,a["artifacts"]["python"],true)],else: results
      record=%{"schema"=>"snake.packages.results/1","state"=>"executed_passed","selection"=>graph_name,
        "artifacts_sha256"=>Files.sha(Files.read(artifact_file)),"native"=>a["native"],"results"=>results,
        "public_registry_publication"=>"not_performed"}
      Files.write_json(Path.join(output,"results.json"),record);record
    rescue
      e ->
        Files.write_json(Path.join(output,"failure.json"),%{"state"=>"executed_failed","error"=>Exception.message(e),"qualified"=>false})
        reraise e,__STACKTRACE__
    end
  end
end
