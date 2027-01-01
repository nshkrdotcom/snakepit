defmodule Snakepit.Contracts.MixProject do
  use Mix.Project

  def project do
    [
      app: :snakepit_contracts,
      version: "0.1.0",
      elixir: "~> 1.18",
      # Package readback uses the installed Hex archive at runtime.
      prune_code_paths: false,
      elixirc_paths: ["lib"],
      deps:
        [
          {:snakepit, path: "../../core/snakepit"},
          {:snakepit_core, path: "../../core/snakepit_core"},
          {:stream_data, "1.4.0", only: :test},
          {:toml, "0.7.0", runtime: false}
        ] ++ native_qualification_deps() ++ runtime_qualification_deps()
    ]
  end

  def application, do: [extra_applications: [:crypto]]

  defp native_qualification_deps do
    if Mix.env() == :test and System.get_env("SNAKEPIT_NATIVE_QUALIFICATION") == "1",
      do: [{:snakepit_sub, path: "../../extensions/snakepit_sub"}],
      else: []
  end

  defp runtime_qualification_deps do
    if Mix.env() == :test and System.get_env("SNAKEPIT_RUNTIME_QUALIFICATION") == "1",
      do: [
        {:snakepit_runtime, path: "../../core/snakepit_runtime"},
        {:snakepit_pool, path: "../../core/snakepit_pool"}
      ],
      else: []
  end
end
