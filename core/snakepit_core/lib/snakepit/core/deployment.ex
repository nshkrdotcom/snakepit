defmodule Snakepit.Core.Deployment do
  @moduledoc """
  Host-local execution plan. No process handles, credential material or
  transport addresses appear in generated descriptors or portable requests.
  """
  alias Snakepit.Core.{Contract, Error}
  @enforce_keys [:id, :authority, :transport, :custody, :shape]
  defstruct [:id, :authority, :transport, :custody, :shape]

  def plan(opts) when is_list(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, config} <- Keyword.validate(opts, [:id, :authority, :transport, :custody]),
         true <- Contract.id?(config[:id]) and Contract.id?(config[:authority]),
         {:ok, shape} <- shape(config[:transport], config[:custody]) do
      {:ok, struct!(__MODULE__, Keyword.put(config, :shape, shape))}
    else
      _ -> {:error, Error.new(:invalid_deployment)}
    end
  end

  defp shape(route, owner) when route in [:socket, :grpc] and
       owner in [:attached, :sub_direct, :sub_independent], do: {:ok, :endpoint}
  defp shape(:stdio, :sub_direct), do: {:ok, :endpoint}
  defp shape(:port, :port_owner), do: {:ok, :endpoint}
  defp shape(:cli, :sub_direct), do: {:ok, :one_shot}
  defp shape(:nif, :embedded), do: {:ok, :local}
  defp shape(_, _), do: :error
end
