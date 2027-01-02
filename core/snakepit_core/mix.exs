defmodule SnakepitCore.MixProject do
  use Mix.Project

  def project do
    [
      app: :snakepit_core,
      description: "Pure invocation, resource and settlement contracts for Snakepit clients.",
      package: [
        licenses: ["MIT"],
        links: %{
          "Source" => "https://github.com/nshkrdotcom/snakepit/tree/main/core/snakepit_core"
        },
        files: ~w(lib mix.exs README.md LICENSE)
      ],
      version: "0.15.0",
      elixir: "~> 1.18",
      deps: []
    ]
  end

  def application, do: []
end
