defmodule Snakepit.MixProject do
  use Mix.Project

  def cli, do: [preferred_envs: ["hex.build": :package, "hex.publish": :package]]

  def project do
    [
      app: :snakepit,
      description: "Supervised execution, admission and guest ownership for Snakepit.",
      package: [
        licenses: ["MIT"],
        links: %{"Source" => "https://github.com/nshkrdotcom/snakepit/tree/main/core/snakepit"},
        files: ~w(lib mix.exs)
      ],
      version: "1.0.0",
      elixir: "~> 1.18",
      deps: [dep(:snakepit_core, "~> 1.0.0", "../snakepit_core")]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]

  defp dep(app, requirement, path) do
    if Mix.env() == :package, do: {app, requirement}, else: {app, path: path}
  end
end
