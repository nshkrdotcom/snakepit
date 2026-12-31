Mix.start()

expected = %{
  "core/snakepit_core" => {:snakepit_core, []},
  "core/snakepit" => {:snakepit, [:snakepit_core]},
  "core/snakepit_pool" => {:snakepit_pool, [:snakepit_core]},
  "core/snakepit_runtime" => {:snakepit_runtime, [:snakepit, :snakepit_core]},
  "extensions/snakepit_sub" => {:snakepit_sub, [:snakepit_core, :snakepit, :sub_core, :sub]},
  "extensions/snakepit_sub_ind" =>
    {:snakepit_sub_ind, [:snakepit_core, :snakepit, :sub_core, :sub_ind_core]},
  "integration/contracts" => {:snakepit_contracts, [:snakepit, :snakepit_core]}
}

optional = %{snakepit_runtime: [:snakepit_pool]}

root = Path.expand("..", __DIR__)

paths =
  Mix.Project.in_project(:snakepit_workspace, root, fn _ ->
    Mix.Project.config()[:blitz_workspace][:projects]
  end)

true = Enum.sort(paths) == Enum.sort(Map.keys(expected))

for path <- paths do
  {app, required} = Map.fetch!(expected, path)

  Mix.Project.in_project(app, Path.join(root, path), fn _ ->
    config = Mix.Project.config()
    ^app = config[:app]
    deps = config[:deps]

    graph =
      for {name, opts} <- deps, is_list(opts) do
        path = Keyword.fetch!(opts, :path)
        :relative = Path.type(path)
        true = File.regular?(Path.join(path, "mix.exs"))
        {name, Keyword.get(opts, :optional, false)}
      end

    selected = for {dep, false} <- graph, do: dep
    opts = for {dep, true} <- graph, do: dep
    extras = for {dep, _, flags} <- deps, flags[:optional], do: dep
    true = Enum.sort(selected) == Enum.sort(required)
    true = Enum.sort(opts ++ extras) == Map.get(optional, app, [])

    for dep <- deps, elem(dep, 0) not in (required ++ opts ++ extras) do
      true =
        elem(dep, 0) in Map.get(
          %{
            snakepit_runtime: [:telemetry, :ex_doc],
            snakepit_contracts: [:stream_data, :toml]
          },
          app,
          []
        )
    end

    IO.puts(inspect({app, selected, opts ++ extras}))
  end)
end
