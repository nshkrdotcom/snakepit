defmodule Snakepit.Worker.Transport do
  @moduledoc """
  Turn a host-selected transport into endpoint options in either topology.
  A binding owns one complete wire contract. Never select a codec by language.
  Custody, registry and scheduling are outside this module.
  """
  alias Snakepit.Core.{Contract, Error}

  def session(id, route, opts) do
    default = if route == :grpc, do: Snakepit.GRPC.SessionBinding
    binding = Keyword.get(opts, :binding, default)

    with true <- Contract.id?(id) and is_atom(binding) and not is_nil(binding),
         true <- Code.ensure_loaded?(binding),
         true <-
           Enum.all?(
             [connect: 3, enqueue: 2, disconnect: 2],
             fn {name, arity} -> function_exported?(binding, name, arity) end
           ) do
      {:ok, Keyword.merge(opts, id: id, binding: binding, session_profile: :multiplex)}
    else
      _ -> Error.deferred("binding.session")
    end
  end

  def endpoint(id, route, opts) when is_atom(route) and not is_nil(route) do
    binding = Keyword.get(opts, :binding, default(route))

    cond do
      not Contract.id?(id) ->
        {:error, Error.new(:invalid_worker)}

      not is_atom(binding) or is_nil(binding) or not Code.ensure_loaded?(binding) ->
        Error.deferred("binding.#{route}")

      not Enum.all?(
        [connect: 1, execute: 2, disconnect: 1],
        fn {name, arity} -> function_exported?(binding, name, arity) end
      ) ->
        {:error, Error.new(:invalid_binding)}

      true ->
        {:ok,
         [
           id: id,
           binding: binding,
           catalog: opts[:catalog],
           principal_resolver: opts[:principal_resolver],
           admission_policy: opts[:admission_policy],
           admission_mode: Keyword.get(opts, :admission_mode, :contract_bound),
           binding_options: Keyword.get(opts, :binding_options, [])
         ]}
    end
  end

  def endpoint(_, _, _), do: {:error, Error.new(:not_an_endpoint)}

  defp default(:grpc), do: Snakepit.GRPC.Binding
  defp default(_), do: nil
end
