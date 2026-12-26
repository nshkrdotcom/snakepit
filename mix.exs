defmodule Snakepit.Workspace.MixProject do
  use Mix.Project

  def project do
    [
      app: :snakepit_workspace,
      version: "1.0.0",
      elixir: "~> 1.18",
      elixirc_paths: [],
      deps: [{:blitz, "== 0.5.0", only: [:dev, :test], runtime: false}],
      aliases: [
        setup: ["deps.get", "blitz.workspace deps_get"],
        test: ["blitz.workspace test"],
        ci: [
          "blitz.workspace deps_get",
          "format --check-formatted",
          "blitz.workspace format",
          "blitz.workspace test"
        ]
      ],
      blitz_workspace: [
        root: __DIR__,
        # Active ordinary QC; future extensions are not workspace projects.
        # Future: extensions/snakepit_grpc, extensions/snakepit_jobs.
        projects: [
          "core/snakepit",
          "core/snakepit_core",
          "core/snakepit_pool",
          "core/snakepit_runtime",
          "extensions/snakepit_sub",
          "extensions/snakepit_sub_ind",
          "integration/contracts"
        ],
        tasks: [
          deps_get: [args: ["deps.get"], preflight?: false],
          format: [
            args: ["format", "--check-formatted", "mix.exs", "{config,lib,test}/**/*.{ex,exs}"]
          ],
          test: [args: ["test", "--warnings-as-errors"], mix_env: "test"]
        ]
      ]
    ]
  end
end
