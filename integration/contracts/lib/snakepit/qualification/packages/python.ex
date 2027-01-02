defmodule Snakepit.Qualification.Packages.Python do
  @moduledoc false
  import Snakepit.Qualification.Packages, only: [sdk_version: 1]
  alias Snakepit.Qualification.Packages.{Files, Command}

  defp python(root),
    do:
      Path.join(
        root,
        if(match?({:win32, _}, :os.type()), do: "Scripts/python.exe", else: "bin/python")
      )

  @doc false
  def create_environment!(ctx, name) do
    root = Path.join(ctx.output, name)
    # Command owns and pins an actual executable, so the default POSIX venv
    # symlink must never be selected as its interpreter route.
    Command.package!(
      ctx,
      ctx.tools["python"],
      ["-m", "venv", "--copies", root],
      ctx.output,
      ctx.env
    )

    python(root)
  end

  defp install(ctx, executable, requirements, wheels, cwd) do
    Command.package!(
      ctx,
      executable,
      [
        "-m",
        "pip",
        "install",
        "--no-index",
        "--find-links",
        wheels,
        "--require-hashes",
        "-r",
        requirements
      ],
      cwd,
      ctx.env
    )
  end

  defp package_info(ctx, interpreter, wheel, cwd) do
    validator = Path.join(ctx.fixtures, "wheel_metadata.py")
    {out, _} = Command.package!(ctx, interpreter, ["-I", validator, wheel], cwd, ctx.env)
    Files.json(String.trim(out))
  end

  def prepare(ctx, packages) do
    wheels = Path.join(ctx.output, "python-wheels")
    File.mkdir!(wheels)

    Enum.each(ctx.external_wheels, fn a ->
      Files.verify_artifact!(a)
      File.cp!(a["path"], Path.join(wheels, Path.basename(a["path"])))
    end)

    builder = create_environment!(ctx, "python-builder")
    install(ctx, builder, ctx.build_requirements, wheels, ctx.output)

    {version, _} =
      Command.package!(
        ctx,
        builder,
        [
          "-I",
          "-c",
          "import sys; sys.version_info >= (3,13) or sys.exit('Python >=3.13 is required'); print(sys.version)"
        ],
        ctx.output,
        ctx.env
      )

    artifacts =
      Enum.map(packages, fn p ->
        source = Files.within!(Path.join(ctx.repositories, p["repository"]), p["source"])
        stage = Path.join([ctx.output, "python-source", p["name"]])
        File.mkdir_p!(stage)
        Files.copy_source!(source, stage)
        dist = Path.join(ctx.output, "python-dist-" <> p["name"])
        File.mkdir!(dist)

        Command.package!(
          ctx,
          builder,
          ["-m", "build", "--sdist", "--wheel", "--no-isolation", "--outdir", dist],
          stage,
          ctx.env
        )

        [sdist] = Path.wildcard(Path.join(dist, "*.tar.gz"))
        [wheel] = Path.wildcard(Path.join(dist, "*.whl"))
        info = package_info(ctx, builder, wheel, ctx.output)

        unless info["name"] == p["name"] and info["version"] == sdk_version(p["name"]) and
                 info["requires_python"] == ">=3.13",
               do: Files.fail("Python SDK metadata mismatch")

        expected_dependencies =
          if p["name"] == "snakebridge-guest",
            do: ["snakepit-guest==" <> sdk_version("snakepit-guest")],
            else: []

        unless Enum.map(info["requirements"], &String.replace(&1, " ", "")) ==
                 expected_dependencies,
               do:
                 Files.fail(
                   "Python SDK dependency closure differs from the exact approved packages"
                 )

        extract = Path.join([ctx.output, "extracted", "python", p["name"]])
        File.mkdir_p!(extract)
        Files.extract_tar!(sdist, extract)
        [sdroot] = File.ls!(extract)
        sdroot = Path.join(extract, sdroot)
        rebuilt = Path.join(ctx.output, "python-sdist-wheel-" <> p["name"])
        File.mkdir!(rebuilt)
        second = create_environment!(ctx, "python-sdist-builder-" <> p["name"])
        install(ctx, second, ctx.build_requirements, wheels, ctx.output)

        Command.package!(
          ctx,
          second,
          ["-m", "build", "--wheel", "--no-isolation", "--outdir", rebuilt],
          sdroot,
          ctx.env
        )

        [rebuilt_wheel] = Path.wildcard(Path.join(rebuilt, "*.whl"))

        unless package_info(ctx, second, rebuilt_wheel, ctx.output) == info,
          do: Files.fail("sdist-built wheel metadata mismatch")

        File.cp!(wheel, Path.join(wheels, Path.basename(wheel)))

        %{
          "name" => p["name"],
          "wheel" => Files.artifact(wheel),
          "sdist" => Files.artifact(sdist),
          "sdist_wheel" => Files.artifact(rebuilt_wheel),
          "root" => sdroot,
          "inventory" => Files.inventory(sdroot),
          "metadata" => info,
          "state" => "packaged_not_verified",
          "python" => String.trim(version)
        }
      end)

    artifacts
  end

  def verify(ctx, artifacts, from_sdist?) do
    label = if from_sdist?, do: "python-sdist", else: "python-wheel"
    wheels = Path.join(ctx.output, label <> "-wheels")
    File.mkdir!(wheels)
    field = if from_sdist?, do: "sdist_wheel", else: "wheel"
    all = Enum.map(artifacts, & &1[field]) ++ ctx.runtime_wheels

    Enum.each(all, fn a ->
      Files.verify_artifact!(a)
      File.cp!(a["path"], Path.join(wheels, Path.basename(a["path"])))
    end)

    reqs =
      Enum.map(artifacts, fn a ->
        "#{a["name"]}==#{sdk_version(a["name"])} --hash=sha256:#{a[field]["sha256"]}\n"
      end)

    requirements = Path.join(ctx.output, label <> "-requirements.txt")
    File.write!(requirements, [reqs, Files.read(ctx.runtime_requirements)])
    runtime = create_environment!(ctx, label <> "-runtime")
    install(ctx, runtime, requirements, wheels, ctx.output)

    witness =
      Enum.find(ctx.witnesses, &(&1["name"] == "python")) ||
        Files.fail("missing installed Python witness")

    Files.verify_artifact!(witness["artifact"])

    {output, command} =
      Command.package!(
        ctx,
        runtime,
        ["-I", witness["artifact"]["path"], "--prefix", Path.dirname(Path.dirname(runtime))],
        ctx.output,
        ctx.env
      )

    observations = witness_result!(output)
    Enum.each(artifacts, &Files.verify_inventory!(&1["root"], &1["inventory"]))

    %{
      "graph" => label,
      "state" => "executed_passed",
      "witness_sha256" => witness["artifact"]["sha256"],
      "evidence" => Snakepit.Qualification.Packages.evidence(ctx, label, [command], observations)
    }
  end

  @doc false
  def witness_result!(output) do
    rows =
      String.split(output, "\n", trim: true)
      |> Enum.filter(&String.starts_with?(&1, "FOUNDATION_WITNESS="))

    unless length(rows) == 1,
      do: Files.fail("installed Python consumer result missing or duplicated")

    result = hd(rows) |> String.replace_prefix("FOUNDATION_WITNESS=", "") |> Files.json()
    validate_witness!(result)
    result
  end

  @doc false
  def validate_witness!(result) do
    Files.keys!(result, ~w(graph results))

    unless result["graph"] == "python" and is_list(result["results"]) and
             length(result["results"]) == 3 and
             Enum.sort(Enum.map(result["results"], & &1["profile"])) ==
               ~w(linked neutral reflection),
           do: Files.fail("all three installed Python consumer profiles are required")

    for row <- result["results"] do
      Files.keys!(row, ~w(profile state process_exit))

      unless row["state"] == "executed_passed" and row["process_exit"] == 0,
        do: Files.fail("installed Python original child did not complete")
    end

    :ok
  end
end
