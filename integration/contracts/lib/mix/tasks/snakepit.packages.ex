defmodule Mix.Tasks.Snakepit.Packages do
  use Mix.Task
  @shortdoc "Prepare and verify isolated packaged consumers across Sub and Snake"
  alias Snakepit.Qualification.Packages
  @impl true
  def run([command | args])
      when command in ["inputs", "prepare", "export", "verify", "check-result"] do
    opts = options!(command, args)

    work = fn ->
      case command do
        "inputs" ->
          Packages.inputs(
            Keyword.fetch!(opts, :repositories),
            Keyword.fetch!(opts, :configuration),
            Keyword.fetch!(opts, :output)
          )

        "prepare" ->
          Packages.prepare(
            Keyword.fetch!(opts, :repositories),
            Keyword.fetch!(opts, :inputs),
            Keyword.fetch!(opts, :output)
          )

        "export" ->
          Packages.export(Keyword.fetch!(opts, :artifacts), Keyword.fetch!(opts, :output))

        "verify" ->
          Packages.verify(
            Keyword.fetch!(opts, :artifacts),
            Keyword.get(opts, :graph, "all"),
            Keyword.fetch!(opts, :output),
            Keyword.get(opts, :host_inputs)
          )

        "check-result" ->
          Packages.check_result(
            Keyword.fetch!(opts, :artifacts),
            Keyword.fetch!(opts, :results),
            Keyword.fetch!(opts, :repositories)
          )
      end
    end

    result = work.()

    public =
      if command == "check-result",
        do: result,
        else: Map.take(result, ~w(schema state selection input_sha256))

    Mix.shell().info(JSON.encode!(public))
  end

  def run(_),
    do:
      Mix.raise("usage: mix snakepit.packages inputs|prepare|export|verify|check-result OPTIONS")

  @doc false
  def options!(command, arguments) do
    {required, optional} =
      case command do
        "inputs" -> {~w(repositories configuration output)a, []}
        "prepare" -> {~w(repositories inputs output)a, []}
        "export" -> {~w(artifacts output)a, []}
        "verify" -> {~w(artifacts output)a, ~w(graph host_inputs)a}
        "check-result" -> {~w(artifacts results repositories)a, []}
      end

    {options, rest, bad} =
      OptionParser.parse(arguments,
        strict: Enum.map(required ++ optional, &{&1, :keep})
      )

    keys = Keyword.keys(options)

    unless rest == [] and bad == [] and length(keys) == length(Enum.uniq(keys)) and
             Enum.all?(required, &Keyword.has_key?(options, &1)),
           do:
             Mix.raise(
               "package command requires each named input once and accepts only its declared options"
             )

    options
  end
end
