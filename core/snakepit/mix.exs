defmodule Snakepit.MixProject do
  use Mix.Project
  def project do
    [app: :snakepit, version: "1.0.0", elixir: "~> 1.18",
     deps: [
        {:telemetry, "~> 1.0"},
       {:snakepit_core, path: "../snakepit_core"},
       {:snakepit_managed, path: "../snakepit_managed"},
       {:snakepit_worker, path: "../snakepit_worker"},
       {:snakepit_grpc, path: "../../extensions/snakepit_grpc"},
       {:snakepit_pool, path: "../snakepit_pool"},
       {:snakepit_direct, path: "../snakepit_direct"},
       {:snakepit_sub, path: "../../extensions/snakepit_sub"},
       {:sub_ind, path: "../../../sub/apps/sub_ind"},
       {:ex_doc, "~> 0.40.5", only: :dev, runtime: false}
     ],
     docs: [
       main: "readme",
       extras: ["../../README.md" | Path.wildcard("../../guides/*.md")],
       assets: %{"../../assets" => "assets"}
     ]]
  end
  # Application loading is inert. The host explicitly adds Snakepit.Runtime to its own tree.
  def application, do: [extra_applications: [:logger, :crypto]]
end
