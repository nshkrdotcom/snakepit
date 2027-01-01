defmodule Snakepit.Qualification.Packages.Hex do
  @moduledoc false
  import Bitwise
  alias Snakepit.Qualification.Packages.{Files, Command, Generated, Native}

  defp normalize(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), normalize(v)} end)
  defp normalize(xs) when is_list(xs), do: Enum.map(xs, &normalize/1)
  defp normalize(x), do: x

  def unpack!(archive, destination) do
    unless Code.ensure_loaded?(Elixir.Hex.Tar) and Elixir.Hex.version() == "2.8.0",
      do: Files.fail("Hex package reader must be exactly 2.8.0")

    bytes = Files.read(archive)
    outer = Files.tar_entries(bytes)

    unless Enum.sort(Enum.map(outer, & &1.path)) ==
             ~w(CHECKSUM VERSION contents.tar.gz metadata.config),
           do: Files.fail("unexpected Hex outer members")

    {:ok, members} = :erl_tar.extract({:binary, bytes}, [:memory])

    contents =
      members |> Map.new(fn {k, v} -> {List.to_string(k), v} end) |> Map.fetch!("contents.tar.gz")

    inner = Files.gunzip(contents) |> Files.tar_entries()
    # Safety/type/size/case checks precede the pinned reader's disk extraction.
    File.mkdir_p!(destination)

    %{metadata: metadata, inner_checksum: inner_hash, outer_checksum: outer_hash} =
      Elixir.Hex.Tar.unpack!({:binary, bytes}, destination)

    unless byte_size(inner_hash) == 32 and byte_size(outer_hash) == 32,
      do: Files.fail("unexpected Hex checksum representation")

    entries = Files.inventory(destination)

    container =
      for e <- inner, e.type == :regular do
        actual =
          Enum.find(entries, &(&1["path"] == e.path)) ||
            Files.fail("Hex extraction omitted member")

        mode = if (e.mode &&& 0o111) == 0, do: "0o644", else: "0o755"
        unless actual["bytes"] == e.bytes, do: Files.fail("Hex extraction size mismatch")

        if not match?({:win32, _}, :os.type()) and actual["mode"] != mode,
          do: Files.fail("Hex extraction executable mode differs from archive")

        Map.put(actual, "mode", mode)
      end
      |> Enum.sort_by(& &1["path"])

    %{
      "metadata" => normalize(metadata),
      "inventory" => entries,
      "container_inventory" => container,
      "inner_checksum" => Base.encode16(inner_hash, case: :lower),
      "outer_checksum" => Base.encode16(outer_hash, case: :lower)
    }
  end

  def validate_projection!(container, source_projection) do
    source = Map.new(source_projection, &{&1["path"], &1})

    for entry <- container do
      unless source[entry["path"]] == entry,
        do: Files.fail("Hex package changed source bytes or executable intent: #{entry["path"]}")
    end

    :ok
  end

  defp projection!(ctx, package, stage, generated) do
    repo = package["repository"]

    mappings = [
      {package["source"], ""}
      | Enum.map(package["extra_sources"], &{&1["source"], &1["destination"]})
    ]

    expected =
      Enum.flat_map(mappings, fn {source, destination} ->
        for entry <- ctx.sources[repo]["files"],
            entry["path"] == source or String.starts_with?(entry["path"], source <> "/") do
          suffix =
            if entry["path"] == source,
              do: "",
              else: String.replace_prefix(entry["path"], source <> "/", "")

          path = Enum.reject([destination, suffix], &(&1 == "")) |> Enum.join("/")
          Map.put(entry, "path", Files.safe!(path))
        end
      end)
      |> Kernel.++(generated)
      |> Enum.sort_by(& &1["path"])

    Files.unique!(Enum.map(expected, & &1["path"]))
    Files.verify_inventory!(stage, expected)
    expected
  end

  def validate_metadata!(meta, package, all_packages) do
    unless meta["name"] == package["name"] and meta["app"] == package["name"] and
             meta["version"] == package["version"] and "MIT" in meta["licenses"],
           do: Files.fail("Hex name/app/version/license mismatch")

    required = package["requirements"]
    actual = meta["requirements"] || %{}

    Enum.each(required, fn {name, expected} ->
      r = Map.get(actual, name) || Files.fail("Hex omitted declared dependency: #{name}")

      unless r["requirement"] == expected["requirement"] and r["optional"] == expected["optional"] and
               r["app"] == name,
             do: Files.fail("Hex dependency version/optional/app mismatch")
    end)

    Enum.each(actual, fn {name, _} ->
      if name in all_packages and not Map.has_key?(required, name),
        do: Files.fail("undeclared internal Hex dependency")
    end)

    unless Enum.any?(meta["files"], &String.starts_with?(&1, "LICENSE")) and
             Enum.any?(meta["files"], &String.starts_with?(&1, "README")),
           do: Files.fail("Hex legal/readme source missing")

    :ok
  end

  def prepare(ctx, packages) do
    Enum.map(packages, fn package ->
      repo = Path.join(ctx.repositories, package["repository"])
      source = Files.within!(repo, package["source"])
      stage = Path.join([ctx.output, "hex-source", package["name"]])
      File.mkdir_p!(stage)
      Files.copy_source!(source, stage)

      Enum.each(package["extra_sources"], fn extra ->
        src = Files.within!(repo, extra["source"])
        dst = Files.within!(stage, extra["destination"])

        case File.lstat!(src).type do
          :directory ->
            Files.copy_source!(src, dst)

          :regular ->
            File.mkdir_p!(Path.dirname(dst))
            File.write!(dst, Files.read(src), [:exclusive])
            File.chmod!(dst, File.stat!(src).mode)

          _ ->
            Files.fail("unsafe extra package source")
        end
      end)

      generated =
        if package["name"] == "sub", do: Native.stage!(ctx.native_bundle, stage), else: []

      projection = projection!(ctx, package, stage, generated)

      env = List.keystore(ctx.env, "MIX_ENV", 0, {"MIX_ENV", "package"})

      tarball =
        Path.join([
          ctx.output,
          "packages",
          package["name"] <> "-" <> package["version"] <> ".tar"
        ])

      File.mkdir_p!(Path.dirname(tarball))
      Command.package!(ctx, ctx.tools["mix"], ["hex.build", "--output", tarball], stage, env)
      dest = Path.join([ctx.output, "extracted", "hex", package["name"]])
      readback = unpack!(tarball, dest)
      validate_metadata!(readback["metadata"], package, Enum.map(packages, & &1["name"]))
      validate_projection!(readback["container_inventory"], projection)

      Map.merge(readback, %{
        "name" => package["name"],
        "root" => dest,
        "archive" => Files.artifact(tarball),
        "state" => "packaged_not_verified",
        "source_projection" => projection,
        "prepared_native_projection" => generated
      })
    end)
  end

  def closure!(graph, artifacts) do
    names = Enum.map(artifacts, & &1["name"])
    selected = graph["packages"]

    unless length(selected) == length(Enum.uniq(selected)) and Enum.all?(selected, &(&1 in names)),
      do: Files.fail("missing/duplicate detached graph package")

    Enum.each(selected, fn name ->
      a = Enum.find(artifacts, &(&1["name"] == name))

      Enum.each(a["metadata"]["requirements"] || %{}, fn {dep, req} ->
        if dep in names and req["optional"] != true and dep not in selected,
          do: Files.fail("detached graph omits required dependency")
      end)
    end)

    selected
  end

  def verify(ctx, artifacts, graph) do
    selected = closure!(graph, artifacts)

    for a <- artifacts do
      Files.verify_artifact!(a["archive"])
      Files.verify_inventory!(a["root"], a["inventory"])
    end

    root = Path.join(ctx.output, "hex-" <> graph["name"])
    File.mkdir!(root)

    deps =
      Enum.map(selected, fn name ->
        a = Enum.find(artifacts, &(&1["name"] == name))
        "{:" <> name <> ", path: " <> inspect(a["root"]) <> ", override: true, env: :package}"
      end)

    source = """
    defmodule ArtifactConsumer.MixProject do
      use Mix.Project
      def project, do: [app: :artifact_consumer, version: "0.0.0", deps: [#{Enum.join(deps, ",\n")}]]
      def application, do: [extra_applications: [:crypto, :logger]]
    end
    """

    File.write!(Path.join(root, "mix.exs"), source)

    if "sub" in selected do
      mode =
        case graph["native_mode"] do
          "source" -> :source
          "prebuilt" -> :prebuilt
          "none" -> :none
        end

      variant = if ctx.native["variant"] == "lean", do: :lean, else: :full
      store = Path.join(root, "native-installations")
      File.mkdir_p!(Path.join(root, "config"))

      File.write!(
        Path.join(root, "config/config.exs"),
        """
        import Config
        config :sub, native: #{inspect(mode)}, native_variant: #{inspect(variant)}, native_install_root: #{inspect(store)}
        """
      )
    end

    host_inputs = Generated.stage!(ctx.host_inputs, root, graph, ctx.native)

    selected_env = [
      {"MIX_ENV", "package"},
      {"CARGO_NET_OFFLINE", "true"},
      {"CARGO_TARGET_DIR", Path.join(root, "native-target")},
      {"HEX_OFFLINE", "1"}
    ]

    keys = Enum.map(selected_env, &elem(&1, 0))
    env = selected_env ++ Enum.reject(ctx.env, &(elem(&1, 0) in keys))

    env =
      if graph["name"] == "remote-only" do
        path = Files.read_json(host_inputs) |> Map.fetch!("remote_only_path")

        unless is_binary(path) and byte_size(path) in 1..32_768 and
                 not String.contains?(path, [<<0>>, "\n", "\r"]),
               do: Files.fail("explicit rustless remote-controller PATH required")

        [{"PATH", path} | Enum.reject(env, fn {k, _} -> k == "PATH" end)]
      else
        env
      end

    for args <- [
          ["deps.get"],
          ["deps.compile"],
          ["compile", "--no-optional-deps", "--warnings-as-errors"]
        ],
        do: Command.package!(ctx, ctx.tools["mix"], args, root, env)

    if "sub" in selected and graph["native_mode"] != "none" do
      for product <- ["subd", "subd_ind"] do
        receipt =
          Files.read_json(
            Path.join(root, "_build/package/lib/sub/priv/installed-#{product}.json")
          )

        unless receipt["target"] == ctx.native["target"] and
                 receipt["variant"] == ctx.native["variant"],
               do: Files.fail("detached native selection mismatch for #{product}")
      end
    end

    probe = """
    deps = Mix.Dep.load_on_environment([]) |> Enum.map(fn d -> %{app: Atom.to_string(d.app), path: d.opts[:dest], scm: inspect(d.scm)} end)
    owners = Path.wildcard("_build/package/lib/*/ebin/*.app") |> Enum.flat_map(fn file ->
      {:ok, [{:application, app, props}]} = :file.consult(String.to_charlist(file))
      Enum.map(Keyword.fetch!(props,:modules), fn m -> %{module: Atom.to_string(m), app: Atom.to_string(app)} end)
    end)
    IO.puts("FOUNDATION_JSON=" <> JSON.encode!(%{dependencies: deps, owners: owners}))
    """

    probe_path = Path.join(root, "resolved_packages.exs")
    File.write!(probe_path, probe)

    {out, _} =
      Command.package!(
        ctx,
        ctx.tools["mix"],
        ["run", "--no-start", "--no-compile", "--no-deps-check", probe_path],
        root,
        env
      )

    rows = String.split(out, "\n") |> Enum.filter(&String.starts_with?(&1, "FOUNDATION_JSON="))
    unless length(rows) == 1, do: Files.fail("detached Mix observation missing")
    facts = hd(rows) |> String.replace_prefix("FOUNDATION_JSON=", "") |> Files.json()
    owned = Enum.map(artifacts, & &1["name"])
    actual = facts["dependencies"] |> Enum.filter(&(&1["app"] in owned))

    unless Enum.sort(Enum.map(actual, & &1["app"])) == Enum.sort(selected),
      do: Files.fail("unselected package leaked into detached closure")

    Enum.each(actual, fn dep ->
      a = Enum.find(artifacts, &(&1["name"] == dep["app"]))

      unless Path.expand(dep["path"]) == a["root"],
        do: Files.fail("live source used by detached Mix consumer")
    end)

    duplicates =
      facts["owners"]
      |> Enum.group_by(& &1["module"])
      |> Enum.filter(fn {_, xs} -> length(xs) != 1 end)

    if duplicates != [], do: Files.fail("duplicate module owners in extracted packages")

    witness =
      Enum.find(ctx.witnesses, &(&1["name"] == graph["witness"])) ||
        Files.fail("missing real package witness")

    Files.verify_artifact!(witness["artifact"])

    invocation =
      if graph["witness"] == "sub",
        do: ["--inputs", host_inputs],
        else: ["--graph", graph["name"], "--inputs", host_inputs]

    {invocation, public_slice_sha256} =
      if graph["witness"] == "bridge" do
        dependency =
          Enum.find(ctx.witnesses, &(&1["name"] == "bridge-public-slice")) ||
            Files.fail("missing shared public invocation witness")

        Files.verify_artifact!(dependency["artifact"])

        {invocation ++
           [
             "--public-slice",
             dependency["artifact"]["path"],
             "--public-slice-sha256",
             dependency["artifact"]["sha256"]
           ], dependency["artifact"]["sha256"]}
      else
        {invocation, nil}
      end

    args =
      ["run", "--no-start", "--no-deps-check", witness["artifact"]["path"]] ++
        graph["args"] ++ invocation

    {witness_output, witness_command} = Command.package!(ctx, ctx.tools["mix"], args, root, env)
    witness_result = witness_result!(witness_output, graph["name"])
    Files.verify_artifact!(witness["artifact"])

    if public_slice_sha256 do
      dependency = Enum.find(ctx.witnesses, &(&1["name"] == "bridge-public-slice"))
      Files.verify_artifact!(dependency["artifact"])
    end

    for a <- artifacts, do: Files.verify_inventory!(a["root"], a["inventory"])

    %{
      "graph" => graph["name"],
      "state" => "executed_passed",
      "resolved" => facts,
      "witness_sha256" => witness["artifact"]["sha256"],
      "witness_result" => witness_result,
      "witness_command" => witness_command,
      "public_slice_sha256" => public_slice_sha256,
      "evidence" =>
        Snakepit.Qualification.Packages.evidence(
          ctx,
          graph["name"],
          [witness_command],
          witness_result
        )
    }
  end

  @doc false
  def witness_result!(output, graph) when is_binary(output) and byte_size(output) <= 8_388_608 do
    observations =
      output
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn line ->
        # Build/runtime diagnostics remain in the pinned command output. Only a
        # complete source-owned artifact-result record can satisfy this join.
        try do
          case Files.json(String.replace_prefix(line, "FOUNDATION_WITNESS=", "")) do
            %{"schema" => "snakebridge.artifact-result/1"} = result ->
              [result]

            %{"schema" => "sub.package-witness/1"} = result when graph == "remote-only" ->
              [result]

            %{"graph" => "neutral"} = result when graph == "neutral" ->
              [result]

            _ ->
              []
          end
        catch
          :error, _ -> []
        end
      end)

    case observations do
      [result] ->
        validate_witness!(result, graph)
        result

      _ ->
        Files.fail("missing, duplicate or mismatched detached Bridge witness result")
    end
  end

  @doc false
  def validate_witness!(result, "neutral") do
    Files.keys!(result, ~w(graph state invocation))

    unless result == %{
             "graph" => "neutral",
             "state" => "executed_passed",
             "invocation" => "completed"
           },
           do: Files.fail("neutral installed invocation evidence missing")

    :ok
  end

  def validate_witness!(result, "remote-only") do
    Files.keys!(result, ~w(schema mode versions result qualification))
    versions = Map.new(~w(sub sub_core sub_host sub_agent sub_ind_core), &{&1, "0.2.0"})

    unless result["schema"] == "sub.package-witness/1" and result["mode"] == "remote-only" and
             result["qualification"] == "actual-installed-consumer" and
             result["versions"] == versions and
             result["result"]["direct"] == "executed-over-mtls" and
             result["result"]["local_artifacts"] == "absent" and
             is_map(result["result"]["independent"]) and
             map_size(result["result"]["independent"]) > 0,
           do: Files.fail("both real remote Sub consumers and rustless closure are required")

    :ok
  end

  def validate_witness!(result, graph) do
    unless is_map(result) and result["schema"] == "snakebridge.artifact-result/1" and
             result["graph"] == graph and result["status"] == "passed" and
             is_list(result["observations"]),
           do: Files.fail("detached Bridge witness identity differs")

    observations = result["observations"]

    expected =
      case graph do
        "both-providers" ->
          for language <- ~w(python rust),
              provider <- ~w(direct independent),
              do: {language, provider}

        "pooled-independent" ->
          for language <- ~w(python rust),
              provider <- ["independent", "independent", "Runtime/Pool/Independent"],
              do: {language, provider}

        name when name in ["direct", "independent"] ->
          for language <- ~w(python rust), do: {language, name}

        name when name in ["runtime-only", "authoring", "external-service"] ->
          for language <- ~w(python rust), do: {language, name}

        _ ->
          Files.fail("unknown installed Bridge graph")
      end

    actual =
      Enum.map(observations, fn row ->
        original = row
        row = if graph == "external-service", do: row["observations"], else: row
        unless is_map(row), do: Files.fail("missing actual language consumer observation")

        cond do
          graph == "runtime-only" ->
            unless row["runtime_only"] == true and row["status"] == "completed",
              do: Files.fail("runtime-only consumer did not complete")

          graph == "authoring" ->
            unless row["generated"] == true and Files.digest?(row["plan_id"]),
              do: Files.fail("actual approved authoring output missing")

          true ->
            unless is_list(row["calls"]) and length(row["calls"]) in 6..128 and
                     ~w(copied retain borrow release stale close_scope) --
                       Enum.map(row["calls"], & &1["id"]) == [],
                   do: Files.fail("required copied/reference/scope histories missing")

            if graph == "external-service" do
              unless original["conversation_cleanup"]["state"] == "complete" and
                       original["process_custody"] == "external_owner" and row["no_sub"] == true,
                     do:
                       Files.fail(
                         "original attached conversation retirement or no-Sub evidence missing"
                       )
            end
        end

        {row["language"], row["provider"] || row["via"] || graph}
      end)

    unless Enum.sort(actual) == Enum.sort(expected),
      do: Files.fail("installed graph language/provider history inventory differs")

    :ok
  end
end
