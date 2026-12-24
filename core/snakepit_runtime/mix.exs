defmodule Snakepit.Runtime.MixProject do
  use Mix.Project

  def project do
    [
      app: :snakepit_runtime,
      version: "1.0.0",
      elixir: "~> 1.18",
      deps: [
        {:telemetry, "~> 1.0"},
        {:snakepit_core, path: "../snakepit_core"},
        {:snakepit, path: "../snakepit"},
        {:snakepit_pool, path: "../snakepit_pool", optional: true},
        {:ex_doc, "~> 0.40.5", only: :dev, runtime: false}
      ],
      docs: [
        main: "readme",
        extras: ["../../README.md" | Path.wildcard("../../guides/*.md")],
        assets: %{"../../assets" => "assets"}
      ]
    ]
  end

  # Application loading is inert. The host explicitly adds Snakepit.Runtime to its own tree.
  def application, do: [extra_applications: [:logger, :crypto]]
end
