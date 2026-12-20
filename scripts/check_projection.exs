defmodule ProjectionCheck do
  @internal ~w(snakepit_lite snakepit_managed snakepit_sub snakebridge_lite snakebridge_channel snakepit_core snakepit_worker snakepit_grpc snakepit_pool
               snakebridge_runtime snakebridge_compiler snakebridge_env snakebridge_observer blitz weld)a

  def run([name, path]) when name in ["snakepit", "snakebridge"] do
    root = Path.expand(path)
    app = String.to_existing_atom(name)
    Mix.start()

    Mix.Project.in_project(app, root, fn _ ->
      config = Mix.Project.config()
      require!(config[:app] == app, "wrong projected OTP app")
      require!(config[:version] == "1.0.0", "wrong projected version")
      deps = Keyword.get(config, :deps, [])
      apps = Enum.map(deps, &elem(&1, 0))
      require!(Enum.all?(@internal, &(&1 not in apps)), "private/tooling dependency leaked")

      for dep <- deps do
        opts = dependency_options(dep)
        require!(!Keyword.has_key?(opts, :path), "projected dependency retains a source path")
      end

      if app == :snakebridge do
        require!(:snakepit in apps, "Bridge must depend on published snakepit")
        pit = Enum.find(deps, &(elem(&1, 0) == :snakepit))

        require!(
          tuple_size(pit) in [2, 3] and is_binary(elem(pit, 1)),
          "snakepit needs a version"
        )

        opts = dependency_options(pit)

        require!(
          !Keyword.has_key?(opts, :git) and !Keyword.has_key?(opts, :github),
          "snakepit must use the versioned Hex declaration"
        )

        require!(
          Keyword.get(opts, :runtime, true) and !Keyword.get(opts, :optional, false),
          "snakepit must be a required runtime dependency"
        )

        for package <- ["snakebridge_guest", "snakebridge_channel", "snakebridge_observe"] do
          require!(
            File.regular?(Path.join(root, "priv/python/#{package}/__init__.py")),
            "Python package missing: #{package}"
          )
        end

        require!(
          File.regular?(Path.join(root, "priv/python/snakebridge_channel/__main__.py")),
          "Runnable Python gRPC entry point missing"
        )

        require!(
          not String.contains?(
            File.read!(Path.join(root, "mix.exs")),
            "SNAKEBRIDGE_DEPENDENCY_MODE"
          ),
          "detached Mix project still selects a source mode"
        )

        for file <- Path.wildcard(Path.join(root, "lib/**/*.ex")) do
          require!(
            not Regex.match?(~r/defmodule\s+Snakepit(?:\.|\s)/, File.read!(file)),
            "Snakepit contract/source copied into Bridge: #{file}"
          )
        end
      else
        require!(
          Path.wildcard(Path.join(root, "priv/**/*.py")) == [],
          "Python guest leaked into Pit"
        )

        require!(
          File.regular?(Path.join(root, "priv/proto/snakepit_channel.proto")),
          "Canonical neutral gRPC schema missing"
        )
      end
    end)

    for relative <- [
          "README.md",
          "LICENSE",
          "guides/architecture.md",
          "guides/verification.md",
          "guides/build_and_release.md"
        ] do
      require!(
        File.regular?(Path.join(root, relative)),
        "Public documentation missing: #{relative}"
      )
    end

    for file <- Path.wildcard(Path.join(root, "{lib,priv}/**/*"), match_dot: true) do
      require!(File.lstat!(file).type != :symlink, "full projection contains a live source link")
    end

    IO.puts(
      "Projection metadata and file boundary checks passed for #{name}; native qualification is separate."
    )
  end

  def run(_), do: raise("Usage: elixir scripts/check_projection.exs snakepit|snakebridge PATH")

  defp dependency_options({_, opts}) when is_list(opts), do: opts
  defp dependency_options({_, _, opts}), do: opts
  defp dependency_options(_), do: []

  defp require!(true, _message), do: :ok
  defp require!(false, message), do: raise(message)
end

ProjectionCheck.run(System.argv())
