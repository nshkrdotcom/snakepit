defmodule Snakepit.SubInd.MixProject do
  use Mix.Project

  def project do
    [
      app: :snakepit_sub_ind,
      version: "0.1.0",
      elixir: ">= 1.18.0",
      deps: [
        {:snakepit, path: "../../core/snakepit"},
        {:snakepit_core, path: "../../core/snakepit_core"},
        {:sub_core, path: "../../../sub_pinned/core/sub_core"},
        {:sub_ind, path: "../../../sub_pinned/apps/sub_ind"}
      ]
    ]
  end

  def application, do: [extra_applications: [:crypto]]
end
