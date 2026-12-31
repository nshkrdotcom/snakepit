defmodule Mix.Tasks.Snakepit.Packages do
  use Mix.Task
  @shortdoc "Prepare and verify isolated packaged consumers across Sub and Snake"
  alias Snakepit.Qualification.Packages
  @impl true
  def run([command | args]) when command in ["inputs","prepare","export","verify","collect"] do
    {opts,rest,bad}=OptionParser.parse(args,strict: [repositories: :string,inputs: :string,output: :string,
      artifacts: :string,graph: :string,configuration: :string,host_inputs: :string,results: :string])
    unless rest==[] and bad==[],do: Mix.raise("unknown package coordinator arguments")
    result=case command do
      "inputs" -> Packages.inputs(Keyword.fetch!(opts,:repositories),Keyword.fetch!(opts,:configuration),Keyword.fetch!(opts,:output))
      "prepare" -> Packages.prepare(Keyword.fetch!(opts,:repositories),Keyword.fetch!(opts,:inputs),Keyword.fetch!(opts,:output))
      "export" -> Packages.export(Keyword.fetch!(opts,:artifacts),Keyword.fetch!(opts,:output))
      "verify" -> Packages.verify(Keyword.fetch!(opts,:artifacts),Keyword.get(opts,:graph,"all"),Keyword.fetch!(opts,:output),Keyword.get(opts,:host_inputs))
      "collect" -> Packages.collect(Keyword.fetch!(opts,:artifacts),Keyword.fetch!(opts,:results),Keyword.fetch!(opts,:repositories))
    end
    Mix.shell().info(JSON.encode!(Map.take(result,~w(schema state selection input_sha256))))
  end
  def run(_),do: Mix.raise("usage: mix snakepit.packages inputs|prepare|export|verify|collect OPTIONS")
end
