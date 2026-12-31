defmodule Mix.Tasks.Snakepit.Qualify do
  use Mix.Task
  @shortdoc "Run exact Q-10–Q-20 foundation assertions with causal receipts"
  @impl true
  def run(["run" | arguments]) do
    {options, rest, bad} = OptionParser.parse(arguments,
      strict: [case: :keep, host_manifest: :keep, output: :keep])
    unless rest == [] and bad == [] and length(options) == 3 and
        length(Keyword.keys(options)) == length(Enum.uniq(Keyword.keys(options))),
      do: Mix.raise("expected --case CASE --host-manifest PATH --output DIR exactly once")
    result = Snakepit.Qualification.Packages.Operation.run!("foundation " <> Keyword.fetch!(options, :case), fn ->
      result = Snakepit.Qualification.Foundation.run(Keyword.fetch!(options, :case),
        Keyword.fetch!(options, :host_manifest), Keyword.fetch!(options, :output))
      unless result["state"] == "executed_passed", do: Mix.raise("foundation gate remains open; read results.json")
      result
    end)
    Mix.shell().info(JSON.encode!(Map.take(result, ~w(schema selection target state qualified))))
    unless result["state"] == "executed_passed", do: Mix.raise("foundation gate remains open; read results.json")
  end
  def run(["prepare-native-renewal" | arguments]) do
    options = exact(arguments, [host_manifest: :string, specification: :string, output: :string])
    result = Snakepit.Qualification.Packages.Operation.run!("prepare native renewal", fn ->
      Snakepit.Qualification.NativeRenewal.prepare(options[:host_manifest], options[:specification], options[:output])
    end)
    Mix.shell().info(JSON.encode!(Map.take(result, ~w(schema root target))))
  end
  def run(["assemble-native-renewal" | arguments]) do
    options = exact(arguments, [controller: :string, deployment: :string, output: :string])
    result = Snakepit.Qualification.NativeRenewal.assemble(options[:controller], options[:deployment], options[:output])
    Mix.shell().info(JSON.encode!(Map.take(result, ~w(schema host))))
  end
  def run(_), do: Mix.raise("usage: mix snakepit.qualify run|prepare-native-renewal|assemble-native-renewal; see qualification/native-renewal.md")
  defp exact(arguments, schema) do
    {options, rest, bad} = OptionParser.parse(arguments,
      strict: Enum.map(schema, fn {key, type} -> {key, [type, :keep]} end))
    unless rest == [] and bad == [] and Enum.sort(Keyword.keys(options)) == Enum.sort(Keyword.keys(schema)),
      do: Mix.raise("required finite arguments must each be supplied exactly once")
    options
  end
end
