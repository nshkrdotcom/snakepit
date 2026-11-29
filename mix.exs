defmodule Snakepit.Workspace.MixProject do
  use Mix.Project
  @compile {:no_warn_undefined, Blitz}

  def project do
    [
      app: :snakepit_workspace,
      version: "1.0.0",
      elixir: "~> 1.18",
      elixirc_paths: [],
      deps: [
        {:blitz, "== 0.5.0", only: [:dev, :test], runtime: false},
        {:weld, "== 0.20.3", only: [:dev, :test], runtime: false},
        {:ex_doc, "~> 0.40.5", only: :dev, runtime: false}
      ],
      aliases: [
        setup: ["deps.get", "blitz.workspace deps_get"],
        test: ["blitz.workspace test"],
        ci: [
          "blitz.workspace deps_get",
          "blitz.workspace compile",
          "blitz.workspace test"
        ],
        docs: &docs/1
      ],
      blitz_workspace: [
        root: __DIR__,
        projects: ["core/*", "extensions/*"],
        tasks: [
          deps_get: [args: ["deps.get"], preflight?: false],
          compile: [args: ["compile", "--warnings-as-errors"]],
          test: [args: ["test", "--warnings-as-errors"], mix_env: "test"]
        ]
      ]
    ]
  end

  defp docs(args) do
    stages =
      for argv <- [["deps.get"], ["docs", "--warnings-as-errors" | args]] do
        %{
          commands: [
            Blitz.command(
              id: "snakepit-docs",
              command: "mix",
              args: argv,
              cd: Path.join(__DIR__, "core/snakepit"),
              env: %{"MIX_ENV" => "dev"}
            )
          ]
        }
      end

    Blitz.run!(stages)
  end
end
