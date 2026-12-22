defmodule SnakepitGRPC.MixProject do
  use Mix.Project

  def project do
    [
      app: :snakepit_grpc,
      version: "1.0.0",
      elixir: "~> 1.18",
      deps: [
        {:snakepit, path: "../../core/snakepit"},
        {:snakepit_core, path: "../../core/snakepit_core"},
        {:grpc, "~> 1.1.0"},
        {:mint, "~> 1.9"},
        {:protobuf, "~> 0.17.1"},
        {:jason, "~> 1.4.5"}
      ]
    ]
  end

  def application, do: [extra_applications: [:logger, :crypto, :ssl]]
end
