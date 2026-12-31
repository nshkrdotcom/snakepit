defmodule Snakepit.Worker.Transport do
  @moduledoc """
  Turn a host-selected transport into endpoint options in either topology.
  A binding owns one complete wire contract. Never select a codec by language.
  Custody, registry and scheduling are outside this module.
  """
  alias Snakepit.Core.{Contract, Error}

  def endpoint(id, route, opts) when is_atom(route) and not is_nil(route) do
    binding = opts[:binding]

    cond do
      not Contract.id?(id) ->
        {:error, Error.new(:invalid_worker)}

      not is_atom(binding) or is_nil(binding) or not Code.ensure_loaded?(binding) ->
        {:error, Error.new(:invalid_binding)}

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
end
