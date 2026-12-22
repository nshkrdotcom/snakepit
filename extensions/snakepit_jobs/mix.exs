defmodule SnakepitJobs.MixProject do
  use Mix.Project

  def project do
    [
      app: :snakepit_jobs,
      version: "1.0.0",
      elixir: "~> 1.18",
      deps: [
        {:snakepit_core, path: "../../core/snakepit_core"},
        {:exqlite, "~> 0.43.0"}
      ]
    ]
  end

  def application, do: [extra_applications: [:crypto]]
end
