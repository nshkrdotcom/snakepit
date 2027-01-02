defmodule Snakepit.Qualification.Packages.Cargo do
  @moduledoc false
  import Snakepit.Qualification.Packages, only: [sdk_version: 1]
  alias Snakepit.Qualification.Packages.{Files, Command}
  @names ~w(snakepit-wire snakepit-guest snakebridge-guest)
  defp machine(ctx, args, directory) do
    Command.package!(ctx, ctx.tools["cargo"], args, directory)
  end

  defp q(s), do: JSON.encode!(s)
  defp value(v) when is_binary(v) or is_number(v) or is_boolean(v), do: JSON.encode!(v)
  defp value(v) when is_list(v), do: "[" <> Enum.map_join(v, ", ", &value/1) <> "]"

  defp value(v) when is_map(v) and not is_struct(v) do
    "{ " <> Enum.map_join(Enum.sort(v), ", ", fn {k, x} -> q(k) <> " = " <> value(x) end) <> " }"
  end

  defp table(name, fields) do
    ["[", name, "]\n", Enum.map(fields, fn {k, v} -> [q(k), " = ", value(v), "\n"] end), "\n"]
  end

  def manifest(package) do
    unless package["name"] in @names and package["version"] == sdk_version(package["name"]),
      do: Files.fail("SDK identity mismatch")

    {:ok, original} = package["manifest_path"] |> Files.read() |> Toml.decode()
    workspace_path = Path.expand("../../Cargo.toml", Path.dirname(package["manifest_path"]))
    {:ok, workspace} = workspace_path |> Files.read() |> Toml.decode()
    inherited = workspace["workspace"] || %{}

    package_fields =
      Map.new(original["package"], fn {key, val} ->
        case val do
          %{"workspace" => true} -> {key, Map.fetch!(inherited["package"] || %{}, key)}
          _ -> {key, val}
        end
      end)

    projected = original |> Map.delete("workspace") |> Map.put("package", package_fields)

    projected =
      case projected["lints"] do
        %{"workspace" => true} -> Map.put(projected, "lints", Map.fetch!(inherited, "lints"))
        _ -> projected
      end

    projected = expand_dependencies(projected, inherited["dependencies"] || %{})

    projected =
      if projected["target"] do
        Map.update!(projected, "target", fn targets ->
          Map.new(targets, fn {selector, body} ->
            {selector, expand_dependencies(body, inherited["dependencies"] || %{})}
          end)
        end)
      else
        projected
      end

    Enum.map_join(Enum.sort(projected), "\n", fn {key, val} -> q(key) <> " = " <> value(val) end) <>
      "\n"
  end

  defp expand_dependencies(body, inherited) do
    Enum.reduce(~w(dependencies dev-dependencies build-dependencies), body, fn key, acc ->
      if acc[key] do
        Map.update!(acc, key, fn ds ->
          Map.new(ds, fn {name, spec} ->
            spec = if is_binary(spec), do: %{"version" => spec}, else: spec

            spec =
              if spec["workspace"] do
                parent = Map.fetch!(inherited, name)
                parent = if is_binary(parent), do: %{"version" => parent}, else: parent
                local = Map.delete(spec, "workspace")

                Map.merge(parent, local)
                |> Map.put(
                  "features",
                  Enum.uniq((parent["features"] || []) ++ (local["features"] || []))
                )
              else
                spec
              end

            actual_name = spec["package"] || name

            spec =
              cond do
                actual_name in @names ->
                  unless spec["version"] == "=" <> sdk_version(actual_name),
                    do: Files.fail("SDK dependency must use exact version")

                  Map.put(spec, "path", "../" <> actual_name)

                spec["path"] || spec["git"] || spec["registry"] ->
                  Files.fail("undeclared nonregistry Cargo dependency")

                true ->
                  spec
              end

            {name, spec}
          end)
        end)
      else
        acc
      end
    end)
  end

  def prepare(ctx, declared) do
    root = Path.join(ctx.output, "cargo-source")
    File.mkdir!(root)

    metadata =
      Enum.flat_map(~w(snakepit snakebridge), fn repo ->
        manifest = Path.join([ctx.repositories, repo, "native/Cargo.toml"])

        {bytes, _} =
          machine(
            ctx,
            [
              "metadata",
              "--manifest-path",
              manifest,
              "--locked",
              "--offline",
              "--no-deps",
              "--format-version=1"
            ],
            ctx.output
          )

        Files.json(bytes)["packages"]
      end)

    selected =
      Enum.map(@names, fn name ->
        Enum.find(metadata, &(&1["name"] == name)) || Files.fail("missing SDK in Cargo metadata")
      end)

    mapping =
      Enum.map(selected, fn p ->
        dir = Path.dirname(p["manifest_path"])

        {listing, _} =
          machine(
            ctx,
            [
              "package",
              "--manifest-path",
              p["manifest_path"],
              "--list",
              "--allow-dirty",
              "--locked",
              "--offline"
            ],
            ctx.output
          )

        paths =
          String.split(listing, "\n", trim: true)
          |> Enum.reject(
            &(&1 in ["Cargo.toml", "Cargo.toml.orig", "Cargo.lock", ".cargo_vcs_info.json"])
          )

        # Cargo lists normalized generated metadata separately. Every copied body is
        # checked against an actual selected source; missing legal files are errors.
        Enum.each(paths, fn path ->
          unless File.regular?(Path.join(dir, path)),
            do: Files.fail("selected Cargo source is missing: #{path}")
        end)

        dst = Path.join(root, p["name"])
        File.mkdir!(dst)
        Files.copy_files!(dir, dst, paths)
        projected = manifest(p)
        File.write!(Path.join(dst, "Cargo.toml"), projected)

        unless Enum.any?(paths, &String.starts_with?(&1, "LICENSE")) and
                 Enum.any?(paths, &String.starts_with?(&1, "README")),
               do: Files.fail("SDK package lacks legal/readme source")

        %{
          "name" => p["name"],
          "source" => dir,
          "source_manifest_sha256" => Files.sha(Files.read(p["manifest_path"])),
          "staged" => dst,
          "staged_manifest_sha256" => Files.sha(projected),
          "files" => Files.inventory(dst),
          "metadata" => p
        }
      end)

    File.write!(
      Path.join(root, "Cargo.toml"),
      table("workspace", [{"resolver", "2"}, {"members", @names}])
    )

    args = ["--manifest-path", Path.join(root, "Cargo.toml")]

    Command.package!(
      ctx,
      ctx.tools["cargo"],
      ["generate-lockfile"] ++ args ++ ["--offline"],
      root,
      ctx.env
    )

    {staged, _} =
      machine(ctx, ["metadata"] ++ args ++ ["--offline", "--no-deps", "--format-version=1"], root)

    compare_metadata!(selected, Files.json(staged)["packages"])
    build = Path.join(ctx.output, "cargo-build")

    Command.package!(
      ctx,
      ctx.tools["cargo"],
      ["package"] ++
        args ++
        [
          "--workspace",
          "--registry",
          "crates-io",
          "--offline",
          "--no-verify",
          "--target-dir",
          build
        ],
      root,
      ctx.env
    )

    provenance = Path.join(ctx.output, "preparation")
    File.mkdir_p!(provenance)
    lock = Path.join(provenance, "cargo-workspace.lock")
    File.cp!(Path.join(root, "Cargo.lock"), lock)
    projection = Path.join(provenance, "cargo-projection.json")
    Files.write_json(projection, mapping)

    artifacts =
      Enum.map(@names, fn name ->
        basename = name <> "-" <> sdk_version(name)
        path = Path.join([build, "package", basename <> ".crate"])
        dest = Path.join([ctx.output, "extracted", "cargo", name])
        File.mkdir_p!(dest)
        entries = Files.extract_tar!(path, dest)
        package_root = Path.join(dest, basename)
        normalized = Files.read(Path.join(package_root, "Cargo.toml"))
        validate_normalized!(normalized, name)

        %{
          "name" => name,
          "archive" => Files.artifact(path),
          "root" => package_root,
          "inventory" => Files.inventory(package_root),
          "container_inventory" => entries,
          "state" => "packaged_not_verified"
        }
        |> Map.put("workspace_lock", Files.artifact(lock))
        |> Map.put("projection", Files.artifact(projection))
      end)

    unless Enum.sort(declared) == Enum.sort(@names), do: Files.fail("unapproved Cargo SDK set")
    artifacts
  end

  @doc false
  def validate_normalized!(bytes, name) when name in @names do
    {:ok, manifest} = Toml.decode(bytes)

    unless manifest["package"]["name"] == name and
             manifest["package"]["version"] == sdk_version(name) and
             Enum.all?(~w(workspace patch replace), &(not Map.has_key?(manifest, &1))),
           do:
             Files.fail(
               "Cargo normalized release manifest has the wrong identity or workspace override"
             )

    scopes = [manifest | Map.values(manifest["target"] || %{})]

    for scope <- scopes,
        key <- ~w(dependencies dev-dependencies build-dependencies),
        {dependency, raw} <- scope[key] || %{} do
      specification = if is_binary(raw), do: %{"version" => raw}, else: raw

      unless is_map(specification) and is_binary(specification["version"]) and
               Enum.all?(
                 ~w(path git branch tag rev registry workspace),
                 &(not Map.has_key?(specification, &1))
               ),
             do: Files.fail("normalized Cargo dependency is not a registry-only declaration")

      actual_name = specification["package"] || dependency

      if actual_name in @names and specification["version"] != "=" <> sdk_version(actual_name),
        do: Files.fail("normalized Cargo SDK dependency changed its exact version")
    end

    :ok
  end

  @doc false
  def validate_observation!(metadata, tls?) do
    packages = metadata["packages"]

    unless is_list(packages) and length(packages) in 3..2048 and
             Enum.all?(
               packages,
               &(is_map(&1) and is_binary(&1["name"]) and is_binary(&1["version"]))
             ),
           do: Files.fail("Cargo graph lacks its actual bounded package observation")

    sdk = Enum.filter(packages, &(&1["name"] in @names))

    unless Enum.sort(Enum.map(sdk, & &1["name"])) == Enum.sort(@names) and
             Enum.all?(sdk, &(&1["version"] == sdk_version(&1["name"]))),
           do: Files.fail("Cargo graph differs from the pinned SDK versions")

    if not tls? and
         Enum.any?(packages, &(&1["name"] in ~w(rustls tokio-rustls native-tls openssl))),
       do: Files.fail("TLS leaked into local SDK closure")

    if tls? and not Enum.any?(packages, &(&1["name"] == "rustls")),
      do: Files.fail("required TLS SDK capability missing")

    if Enum.any?(
         packages,
         &(&1["name"] in ~w(trustfall trustfall_rustdoc rustdoc-types snakebridge-rust-observer))
       ),
       do: Files.fail("authoring tool leaked into public SDK runtime closure")

    :ok
  end

  def compare_metadata!(before, after_) do
    fields = ~w(name version edition license license_file links features)

    for p <- before do
      q = Enum.find(after_, &(&1["name"] == p["name"])) || Files.fail("missing staged metadata")

      unless Map.take(p, fields) == Map.take(q, fields),
        do: Files.fail("Cargo staging changed package meaning")

      dep = fn ds ->
        ds
        |> Enum.map(
          &Map.take(&1, ~w(name rename req kind optional uses_default_features features target))
        )
        |> Enum.sort()
      end

      unless dep.(p["dependencies"]) == dep.(q["dependencies"]),
        do: Files.fail("Cargo staging changed dependency requirements")

      target = fn ts ->
        ts |> Enum.map(&Map.take(&1, ~w(name kind crate_types required-features))) |> Enum.sort()
      end

      unless target.(p["targets"]) == target.(q["targets"]),
        do: Files.fail("Cargo staging changed targets")
    end

    :ok
  end

  def verify(ctx, artifacts, tls?) do
    Enum.each(artifacts, fn a ->
      Files.verify_artifact!(a["archive"])
      Files.verify_artifact!(a["workspace_lock"])
      Files.verify_artifact!(a["projection"])
      Files.verify_inventory!(a["root"], a["inventory"])
      validate_normalized!(Files.read(Path.join(a["root"], "Cargo.toml")), a["name"])
    end)

    root = Path.join(ctx.output, if(tls?, do: "cargo-tls", else: "cargo-local"))
    File.mkdir!(root)
    File.mkdir!(Path.join(root, "src"))

    deps =
      Enum.map(@names, fn name ->
        fields = [{"version", "=" <> sdk_version(name)}]

        fields =
          if name == "snakepit-guest",
            do:
              fields ++
                [{"default-features", false}, {"features", if(tls?, do: ["tls"], else: [])}],
            else: fields

        table("dependencies." <> q(name), fields)
      end)

    patches =
      Enum.map(artifacts, fn a ->
        table("patch.crates-io." <> q(a["name"]), [{"path", a["root"]}])
      end)

    File.write!(Path.join(root, "Cargo.toml"), [
      table("package", [
        {"name", if(tls?, do: "package_tls_consumer", else: "package_local_consumer")},
        {"version", "0.0.0"},
        {"edition", "2021"}
      ]),
      deps,
      patches
    ])

    Files.copy_files!(ctx.fixtures, Path.join(root, "src"), ["lib.rs"])
    Command.package!(ctx, ctx.tools["cargo"], ["generate-lockfile", "--offline"], root, ctx.env)

    commands =
      for task <- ~w(build test) do
        {_, receipt} =
          Command.package!(ctx, ctx.tools["cargo"], [task, "--frozen"], root, ctx.env)

        receipt
      end

    {raw, metadata_command} = machine(ctx, ["metadata", "--frozen", "--format-version=1"], root)
    metadata = Files.json(raw)

    Enum.each(metadata["packages"], fn p ->
      if p["name"] in @names do
        if Enum.any?(p["dependencies"], &(&1["path"] != nil)),
          do: Files.fail("normalized SDK has a path dependency")

        a = Enum.find(artifacts, &(&1["name"] == p["name"]))

        unless Path.dirname(p["manifest_path"]) == a["root"] and
                 p["version"] == sdk_version(p["name"]),
               do: Files.fail("SDK resolved outside verified artifact")
      else
        unless p["source"] != nil or Path.dirname(p["manifest_path"]) == root,
          do: Files.fail("undeclared Cargo source path")
      end
    end)

    validate_observation!(metadata, tls?)
    Enum.each(artifacts, &Files.verify_inventory!(&1["root"], &1["inventory"]))
    graph = if(tls?, do: "cargo-tls", else: "cargo-local")

    %{
      "graph" => graph,
      "state" => "executed_passed",
      "metadata" => metadata,
      "evidence" =>
        Snakepit.Qualification.Packages.evidence(
          ctx,
          graph,
          commands ++ [metadata_command],
          metadata
        )
    }
  end
end
