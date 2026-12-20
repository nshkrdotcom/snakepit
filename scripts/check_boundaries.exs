Mix.start()

expected = [
  snakepit_core: [],
  snakepit_worker: [:snakepit_core],
  snakepit_lite: [:snakepit_core, :snakepit_worker],
  snakepit_managed: [:snakepit_core, :snakepit_worker],
  snakepit_sub: [:snakepit_worker],
  snakepit_grpc: [:snakepit_core],
  snakepit_pool: [:snakepit_core],
  snakepit: [:snakepit_managed, :snakepit_core, :snakepit_worker, :snakepit_grpc, :snakepit_pool]
]

for {app, required} <- expected do
  group = if app in [:snakepit_grpc, :snakepit_sub], do: "extensions", else: "core"
  path = Path.join([__DIR__, "..", group, Atom.to_string(app)])

  Mix.Project.in_project(app, path, fn _ ->
    config = Mix.Project.config()
    unless config[:app] == app, do: raise("Wrong source app for #{app}")
    deps = Keyword.get(config, :deps, [])
    names = Enum.map(deps, &elem(&1, 0))
    internal = Enum.filter(names, &String.starts_with?(Atom.to_string(&1), "snakepit"))

    unless Enum.sort(internal) == Enum.sort(required),
      do: raise("Wrong internal dependencies for #{app}: #{inspect(internal)}")

    if app in [:snakepit_lite, :snakepit_managed, :snakepit_core, :snakepit_pool, :snakepit_worker] do
      unless Enum.sort(names) == Enum.sort(required),
        do: raise("Unexpected external dependency in independent component #{app}")
    end

    unless Enum.all?([:blitz, :weld], &(&1 not in names)),
      do: raise("Tooling dependency entered #{app}")
  end)
end

IO.puts("Native Mix source dependency boundaries match the Lite and Full source graph.")
