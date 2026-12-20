defmodule Snakepit.Managed.MixProject do
  use Mix.Project
  def project do
    [app: :snakepit_managed, version: "1.0.0", elixir: "~> 1.18",
     deps: [{:snakepit_core, path: "../snakepit_core"},
            {:snakepit_worker, path: "../snakepit_worker"}]]
  end
  def application, do: [extra_applications: [:crypto, :logger]]
end
