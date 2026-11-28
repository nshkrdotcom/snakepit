defmodule Snakepit.MixProject do
  use Mix.Project
  @version __DIR__ |> Path.join("VERSION") |> File.read!() |> String.trim()

  def project do
    [
      app: :snakepit,
      version: @version,
      elixir: "~> 1.18",
      description: "Foreign execution ownership contracts and local runtime skeleton",
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: [
        {:ex_doc, "~> 0.40.5", only: :dev, runtime: false},
        {:grpc, "~> 1.1.0"},
        {:mint, "~> 1.11"},
        {:protobuf, "~> 0.17.1"},
        {:telemetry, "~> 1.4"}
      ],
      package: [
        licenses: ["MIT"],
        links: %{"Source" => "https://github.com/nshkrdotcom/snakepit"},
        files: ~w(lib priv mix.exs README.md VERSION LICENSE)
      ]
    ]
  end

  # There is deliberately no application callback. The host explicitly owns
  # Snakepit.Runtime as a child. Loading a dependency must not start a guest.
  def application, do: [extra_applications: [:logger, :crypto]]

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]
end
