defmodule SnakepitSub.MixProject do
  use Mix.Project

  def project do
    [
      app: :snakepit_sub,
      version: "0.1.0",
      elixir: ">= 1.20.0",
      deps: [
        {:snakepit_worker, path: "../../core/snakepit_worker"},
        {:sub, path: "../../../sub/apps/sub"}
      ]
    ]
  end
end
