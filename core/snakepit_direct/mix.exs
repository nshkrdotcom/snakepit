defmodule Snakepit.Direct.MixProject do
  use Mix.Project
  def project do
    [app: :snakepit_direct, version: "1.0.0", elixir: "~> 1.18",
     deps: [{:snakepit_core, path: "../snakepit_core"},
            {:snakepit_worker, path: "../snakepit_worker"},
            {:snakepit_sub, path: "../../extensions/snakepit_sub"},
            {:snakepit_managed, path: "../snakepit_managed", optional: true}]]
  end
  def application, do: [extra_applications: [:crypto, :logger]]
end
