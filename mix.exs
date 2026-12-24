defmodule Snakepit.Workspace.MixProject do
  use Mix.Project
  @compile {:no_warn_undefined, Blitz}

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
        ci: ["blitz.workspace deps_get", "blitz.workspace test"],
        docs: &docs/1
      ],
      blitz_workspace: [
        root: __DIR__,
        projects: ["core/*", "extensions/*"],
        tasks: [
          deps_get: [args: ["deps.get"], preflight?: false],
          test: [args: ["test", "--warnings-as-errors"], mix_env: "test"]
        ]
      ]
    ]
  end

  defp docs(args) do
    Mix.Task.run("deps.loadpaths")

    Blitz.run!([
      %{
        commands: [
          Blitz.command(
            id: "snakepit-docs",
            command: "mix",
            args: ["docs", "--warnings-as-errors" | args],
            cd: Path.join(__DIR__, "core/snakepit_runtime"),
            env: %{"MIX_ENV" => "dev"}
          )
        ]
      }
    ])
  end
end
