defmodule SnakepitWorker.MixProject do
  use Mix.Project

  def project do
    [
      app: :snakepit_worker,
      version: "1.0.0",
      elixir: "~> 1.18",
      deps: [{:snakepit_core, path: "../snakepit_core"}]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto]]
end
