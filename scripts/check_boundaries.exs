Mix.start()

expected = [
  snakepit_core: [],
  snakepit: [:snakepit_core],
  snakepit_pool: [:snakepit_core],
  snakepit_runtime: [:snakepit, :snakepit_core],
  snakepit_grpc: [:snakepit_core, :snakepit],
  snakepit_jobs: [:snakepit_core],
  snakepit_sub: [:snakepit_core, :snakepit, :sub_core, :sub],
  snakepit_sub_ind: [:snakepit_core, :snakepit, :sub_core, :sub_ind]
]

optional = %{snakepit_runtime: [:snakepit_pool]}

root = Path.expand("..", __DIR__)

paths =
  Mix.Project.in_project(:snakepit_workspace, root, fn _ ->
    Mix.Project.config()[:blitz_workspace][:projects]
  end)

true =
  Enum.sort(Enum.map(paths, &Path.basename/1)) ==
    Enum.sort(Enum.map(Keyword.keys(expected), &Atom.to_string/1))

for {app, required} <- expected do
  [path] = Enum.filter(paths, &(Path.basename(&1) == Atom.to_string(app)))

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
            snakepit_jobs: [:exqlite],
            snakepit_grpc: [:mint, :jason, :grpc, :protobuf]
          },
          app,
          []
        )
    end

    IO.puts(inspect({app, selected, opts ++ extras}))
  end)
end
