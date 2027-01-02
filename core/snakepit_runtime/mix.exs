defmodule Snakepit.Runtime.MixProject do
  use Mix.Project

  def cli, do: [preferred_envs: ["hex.build": :package, "hex.publish": :package]]

  def project do
    [
      app: :snakepit_runtime,
      description: "Host composition and lifecycle management for Snakepit.",
      package: [
        licenses: ["MIT"],
        links: %{
          "Source" => "https://github.com/nshkrdotcom/snakepit/tree/main/core/snakepit_runtime"
        },
        files: ~w(lib mix.exs README.md LICENSE)
      ],
      version: "0.15.0",
      elixir: "~> 1.18",
      deps: [
        {:telemetry, "~> 1.0"},
        dep(:snakepit_core, "0.15.0", "../snakepit_core"),
        dep(:snakepit, "0.15.0", "../snakepit"),
        dep(:snakepit_pool, "0.15.0", "../snakepit_pool", optional: true),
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

  defp dep(app, requirement, path, opts \\ []) do
    if Mix.env() == :package, do: {app, requirement, opts}, else: {app, [path: path] ++ opts}
  end
end
