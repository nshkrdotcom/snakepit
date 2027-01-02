defmodule Snakepit.Qualification.Packages.Runner do
  @moduledoc false
  alias Snakepit.Qualification.Packages.{Files, Command}

  def prepare!(ctx) do
    owner = Path.join([ctx.repositories, "snakepit", "integration", "contracts"])
    root = Path.join(ctx.output, "coordinator")
    File.mkdir!(root)

    selected =
      ["lib/mix/tasks/snakepit.packages.ex", "lib/snakepit/qualification/packages.ex"] ++
        Enum.map(
          Files.files(Path.join(owner, "lib/snakepit/qualification/packages")),
          &("lib/snakepit/qualification/packages/" <> &1)
        ) ++
        Enum.map(
          Files.files(Path.join(owner, "qualification/packages")),
          &("qualification/packages/" <> &1)
        )

    Files.copy_files!(owner, root, selected)

    File.write!(Path.join(root, "mix.exs"), """
    defmodule Snakepit.PackageCoordinator.MixProject do
      use Mix.Project
      def project, do: [app: :snakepit_package_coordinator, version: "0.15.0", elixir: "~> 1.18",
        deps: [{:toml, "0.7.0", runtime: false}]]
      def application, do: [extra_applications: [:crypto]]
    end
    """)

    # A finite tool-only projection allows the verifier itself to run after the
    # three product checkouts and all package staging trees become inaccessible.
    # No product module, package, VCS history or compiled cache enters this root.
    env = [
      {"MIX_ENV", "package"},
      {"MIX_BUILD_PATH", Path.join(ctx.output, "coordinator-build")},
      {"MIX_DEPS_PATH", Path.join(ctx.output, "coordinator-deps")}
      | Enum.reject(ctx.env, fn {k, _} -> k in ["MIX_ENV", "MIX_BUILD_PATH", "MIX_DEPS_PATH"] end)
    ]

    Command.package!(ctx, ctx.tools["mix"], ["deps.get"], root, env)
    Command.package!(ctx, ctx.tools["mix"], ["compile", "--warnings-as-errors"], root, env)

    unless File.regular?(Path.join(root, "mix.lock")),
      do: Files.fail("real coordinator dependency lock missing")

    %{
      "root" => root,
      "inventory" => Files.inventory(root),
      "state" => "compiled_tool_source_projection"
    }
  end
end
