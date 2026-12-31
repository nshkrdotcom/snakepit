defmodule Mix.Tasks.Snakepit.Qualify do
  use Mix.Task
  @shortdoc "Run exact Q-10–Q-20 foundation assertions with causal receipts"
  @impl true
  def run(["run" | arguments]) do
    {options, rest, bad} = OptionParser.parse(arguments,
      strict: [case: :string, host_manifest: :string, output: :string])
    unless rest == [] and bad == [] and length(options) == 3 and
        length(Keyword.keys(options)) == length(Enum.uniq(Keyword.keys(options))),
      do: Mix.raise("expected --case CASE --host-manifest PATH --output DIR exactly once")
    result = Snakepit.Qualification.Foundation.run(Keyword.fetch!(options, :case),
      Keyword.fetch!(options, :host_manifest), Keyword.fetch!(options, :output))
    Mix.shell().info(JSON.encode!(Map.take(result, ~w(schema selection target state qualified))))
    unless result["state"] == "executed_passed", do: Mix.raise("foundation gate remains open; read results.json")
  end
  def run(_), do: Mix.raise("usage: mix snakepit.qualify run --case Q-10|all-pit --host-manifest PATH --output DIR")
end
