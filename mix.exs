defmodule Snakepit.Workspace.MixProject do
  use Mix.Project

  def project do
    [
      app: :snakepit_workspace,
      version: "1.0.0-dev.0",
      elixir: "~> 1.18",
      elixirc_paths: [],
      deps: [
        {:blitz, "0.5.0", only: [:dev, :test], runtime: false},
        {:weld, "0.20.3", only: [:dev, :test], runtime: false}
      ],
      aliases: [
        setup: ["deps.get", "blitz.workspace deps_get"],
        test: ["blitz.workspace test"],
        ci: ["blitz.workspace compile", "blitz.workspace test"]
      ],
      blitz_workspace: [
        root: __DIR__,
        projects: ["apps/*"],
        tasks: [
          deps_get: [args: ["deps.get"], preflight?: false],
          compile: [args: ["compile", "--warnings-as-errors"]],
          test: [args: ["test", "--warnings-as-errors"], mix_env: "test"]
        ]
      ]
    ]
  end
end
