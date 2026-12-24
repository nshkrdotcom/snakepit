defmodule Snakepit.Sub.MixProject do
  use Mix.Project

  def project do
    [
      app: :snakepit_sub,
      version: "0.1.0",
      elixir: ">= 1.20.0",
      deps: [
        {:snakepit, path: "../../core/snakepit"},
        {:snakepit_core, path: "../../core/snakepit_core"},
        {:sub_core, path: "../../../sub/core/sub_core"},
        {:sub, path: "../../../sub/apps/sub"}
      ]
    ]
  end

  def application, do: [extra_applications: [:crypto]]
end
