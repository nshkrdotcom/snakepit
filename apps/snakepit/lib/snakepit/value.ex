defmodule Snakepit.Value do
  @moduledoc """
  Inert scalar, text, bytes, list, map, scoped handle or namespaced extension.
  String keys are ordinary data. Omission is represented by an absent key.
  The admission estimate counts logical payload storage. A binding must separately
  reject oversized frames before allocating and decoding them.
  """
  import Bitwise, only: [<<<: 2]
  alias Snakepit.Contract
  alias Snakepit.Contract.{Error, Handle}

  @type t ::
          nil
          | boolean()
          | integer()
          | float()
          | binary()
          | {:bytes, binary()}
          | [t()]
          | %{optional(binary()) => t()}
          | Handle.t()
          | {:extension, binary(), pos_integer(), t()}
  @spec validate(t(), keyword()) :: :ok | {:error, Error.t()}
  def validate(value, opts \\ []) do
    case estimated_bytes(value, opts) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @spec estimated_bytes(t(), keyword()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def estimated_bytes(value, opts \\ []) do
    max_bytes = Keyword.get(opts, :max_bytes, 1_048_576)
    max_items = Keyword.get(opts, :max_items, 1024)
    max_depth = Keyword.get(opts, :max_depth, 32)

    try do
      {left, _nodes} = visit(value, max_depth, {max_bytes, max_items})
      {:ok, max_bytes - left}
    catch
      {:value_error, code} -> {:error, Error.new(code)}
    end
  end

  @doc "Collect embedded handles from a previously validated value."
  def handles(%Handle{} = handle), do: [handle]
  def handles({:extension, _name, _version, value}), do: handles(value)
  def handles(value) when is_list(value), do: Enum.flat_map(value, &handles/1)
  def handles(value) when is_map(value), do: Enum.flat_map(value, fn {_, v} -> handles(v) end)
  def handles(_), do: []

  @doc "Every nested handle in a validated value must match the exact route and strict scope."
  def scoped?(value, scope, route) do
    Enum.all?(handles(value), fn handle ->
      scope != nil and route != nil and handle.scope_id == scope.id and handle.route == route and
        {scope.authority, scope.pool, scope.epoch} == {route.authority, route.pool, route.epoch}
    end)
  end

  defp charge({bytes, nodes}, used) when bytes >= used and nodes > 0,
    do: {bytes - used, nodes - 1}

  defp charge(_, _), do: throw({:value_error, :value_limit})

  defp visit(_, depth, _) when depth < 0, do: throw({:value_error, :value_limit})
  defp visit(v, _, left) when is_boolean(v) or is_nil(v), do: charge(left, 1)

  defp visit(v, _, left) when is_integer(v) do
    if v >= -(1 <<< 255) and v < 1 <<< 255,
      do: charge(left, 33),
      else: throw({:value_error, :integer_limit})
  end

  defp visit(v, _, left) when is_float(v), do: charge(left, 9)

  defp visit(v, _, left) when is_binary(v) do
    left = charge(left, byte_size(v) + 1)
    if String.valid?(v), do: left, else: throw({:value_error, :invalid_text})
  end

  defp visit({:bytes, bytes}, _, left) when is_binary(bytes),
    do: charge(left, byte_size(bytes) + 1)

  defp visit(%Handle{} = h, _, left) do
    if Contract.route?(h.route) and Enum.all?([h.scope_id, h.kind, h.id], &Contract.id?/1) do
      parts = [
        h.scope_id,
        h.kind,
        h.id,
        h.route.authority,
        h.route.pool,
        h.route.epoch,
        h.route.slot,
        h.route.generation
      ]

      charge(left, 1 + Enum.sum(Enum.map(parts, &byte_size/1)))
    else
      throw({:value_error, :invalid_handle})
    end
  end

  defp visit({:extension, name, version, value}, depth, left)
       when is_integer(version) and version in 1..2_147_483_647 do
    if Contract.id?(name),
      do: visit(value, depth - 1, charge(left, byte_size(name) + 5)),
      else: throw({:value_error, :invalid_extension})
  end

  defp visit(v, depth, left) when is_list(v), do: visit_list(v, depth - 1, charge(left, 1))

  defp visit(v, depth, left) when is_map(v) and not is_struct(v) do
    Enum.reduce(v, charge(left, 1), fn
      {key, value}, budget when is_binary(key) ->
        visit(value, depth - 1, visit(key, depth - 1, budget))

      _, _ ->
        throw({:value_error, :invalid_key})
    end)
  end

  defp visit(_, _, _), do: throw({:value_error, :invalid_value})
  defp visit_list([], _, left), do: left

  defp visit_list([head | tail], depth, left),
    do: visit_list(tail, depth, visit(head, depth, left))

  defp visit_list(_, _, _), do: throw({:value_error, :invalid_value})
end
