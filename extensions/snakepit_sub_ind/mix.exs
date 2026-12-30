defmodule Snakepit.SubInd.MixProject do
  use Mix.Project

  def cli, do: [preferred_envs: ["hex.build": :package, "hex.publish": :package]]

  def project do
    [
      app: :snakepit_sub_ind,
      description: "Independent guest execution and recovery for Snakepit using Sub.",
      package: [
        licenses: ["MIT"],
        links: %{
          "Source" =>
            "https://github.com/nshkrdotcom/snakepit/tree/main/extensions/snakepit_sub_ind"
        },
        files: ~w(lib mix.exs)
      ],
      version: "0.1.0",
      elixir: ">= 1.18.0",
      deps: [
        dep(:snakepit, "~> 1.0.0", "../../core/snakepit"),
        dep(:snakepit_core, "~> 1.0.0", "../../core/snakepit_core"),
        dep(:sub_core, "~> 0.1.0", "../../../sub_pinned/core/sub_core"),
        dep(:sub_ind_core, "~> 0.1.0", "../../../sub_pinned/core/sub_ind_core")
      ]
    ]
  end

  def application, do: [extra_applications: [:crypto]]

  defp dep(app, requirement, path) do
    if Mix.env() == :package, do: {app, requirement}, else: {app, path: path}
  end
end
