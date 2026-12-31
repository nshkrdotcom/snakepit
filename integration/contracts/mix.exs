defmodule Snakepit.Contracts.MixProject do
  use Mix.Project

  def project do
    [
      app: :snakepit_contracts,
      version: "0.1.0",
      elixir: "~> 1.18",
      elixirc_paths: ["lib"],
      deps: [
        {:snakepit, path: "../../core/snakepit"},
        {:snakepit_core, path: "../../core/snakepit_core"},
        {:stream_data, "1.4.0", only: :test},
        {:toml, "0.7.0", runtime: false}
      ]
    ]
  end

  def application, do: [extra_applications: [:crypto]]
end
