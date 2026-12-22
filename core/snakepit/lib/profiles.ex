defmodule Snakepit.Direct.Profiles do
  @moduledoc "Host presets. An extension supplies its own declarations as values."
  alias Snakepit.Core.{Deployment, Error}
  alias Snakepit.Core.Deployment.{Transport, Custody}

  def plan(opts, id) do
    with {:ok, wire} <- transport(Keyword.get(opts, :transport, :stdio)),
         {:ok, owner} <- custody(Keyword.get(opts, :custody, :sub_direct)),
         true <- owner.id != :sub_independent do
      Deployment.plan(
        id,
        Keyword.get(opts, :authority, "local"),
        wire,
        owner,
        Keyword.get(opts, :needs, %{})
      )
    else
      false -> {:error, Error.new(:managed_custody_required)}
      error -> error
    end
  end

  defp transport(%Transport{} = declaration), do: {:ok, declaration}
  defp transport(:socket), do: wire(:socket, :endpoint, :direct_channel)
  defp transport(:grpc), do: wire(:grpc, :endpoint, :direct_channel, [:scope, :cursor])
  defp transport(:stdio), do: wire(:stdio, :endpoint, :console, [:scope])
  defp transport(:port), do: wire(:port, :endpoint, :owned_port)
  defp transport(:cli), do: wire(:cli, :one_shot, :launch)
  defp transport(:nif), do: wire(:nif, :local, :in_vm)
  defp transport(_), do: {:error, Error.new(:invalid_deployment)}

  defp wire(id, shape, need, resources \\ []),
    do:
      {:ok,
       %Transport{
         id: id,
         shape: shape,
         requires: [need],
         resources: resources,
         representations: [:copy]
       }}

  defp custody(%Custody{} = declaration), do: {:ok, declaration}
  defp custody(:attached), do: owner(:attached, :binding, [:direct_channel])
  defp custody(:port_owner), do: owner(:port_owner, :binding, [:owned_port])
  defp custody(:sub_direct), do: owner(:sub_direct, :owner, [:direct_channel, :console, :launch])
  defp custody(:sub_independent), do: {:error, Error.new(:managed_custody_required)}
  defp custody(:embedded), do: owner(:embedded, :executor, [:in_vm], :embedded)
  defp custody(_), do: {:error, Error.new(:invalid_deployment)}

  defp owner(id, driver, provides, isolation \\ :external),
    do: {:ok, %Custody{id: id, driver: driver, provides: provides, isolation: isolation}}
end
