defmodule Snakepit.MixProject do
  use Mix.Project

  def cli, do: [preferred_envs: ["hex.build": :package, "hex.publish": :package]]

  def project do
    [
      app: :snakepit,
      test_ignore_filters: ["test/support/guest_fixture.ex"],
      description: "Supervised execution, admission and guest ownership for Snakepit.",
      package: [
        licenses: ["MIT"],
        links: %{"Source" => "https://github.com/nshkrdotcom/snakepit/tree/main/core/snakepit"},
        files: ~w(lib mix.exs README.md LICENSE)
      ],
      version: "0.15.0",
      elixir: "~> 1.18",
      deps: [dep(:snakepit_core, "0.15.0", "../snakepit_core")]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto, :ssl, :public_key]]

  defp dep(app, requirement, path) do
    if Mix.env() == :package, do: {app, requirement}, else: {app, path: path}
  end
end
