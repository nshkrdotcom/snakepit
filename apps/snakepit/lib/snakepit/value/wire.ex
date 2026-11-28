defmodule Snakepit.Value.Wire do
  @moduledoc """
  Version-one explicitly tagged value tree. The binding performs a bounded frame
  parse before calling decode/1. An ordinary map never gains tag semantics from
  its contents. Unknown/malformed tags and non-canonical numeric/base64 forms fail.
  """
  alias Snakepit.Contract.{Error, Handle, Route}
  alias Snakepit.Value

  @spec encode(Value.t()) :: {:ok, map()} | {:error, Error.t()}
  def encode(value) do
    with :ok <- Value.validate(value), do: {:ok, encode_node(value)}
  end

  @spec decode(map()) :: {:ok, Value.t()} | {:error, Error.t()}
  def decode(tree) do
    try do
      if :erlang.external_size(tree) > 2_500_000, do: invalid()
      {value, _} = read(tree, 0, 1024)
      with :ok <- Value.validate(value), do: {:ok, value}
    catch
      :invalid_wire_value -> {:error, Error.new(:invalid_wire_value)}
    end
  end

  defp encode_node(nil), do: %{"t" => "null"}
  defp encode_node(v) when is_boolean(v), do: %{"t" => "bool", "v" => v}
  defp encode_node(v) when is_integer(v), do: %{"t" => "int", "v" => Integer.to_string(v)}
  defp encode_node(v) when is_float(v), do: %{"t" => "float", "v" => v}
  defp encode_node(v) when is_binary(v), do: %{"t" => "text", "v" => v}
  defp encode_node({:bytes, v}), do: %{"t" => "bytes", "v" => Base.encode64(v)}

  defp encode_node({:extension, ns, ver, v}),
    do: %{"t" => "ext", "ns" => ns, "version" => ver, "v" => encode_node(v)}

  defp encode_node(%Handle{} = h) do
    r = h.route

    route = %{
      "authority" => r.authority,
      "pool" => r.pool,
      "epoch" => r.epoch,
      "slot" => r.slot,
      "generation" => r.generation
    }

    %{"t" => "handle", "route" => route, "scope_id" => h.scope_id, "id" => h.id, "kind" => h.kind}
  end

  defp encode_node(v) when is_list(v), do: %{"t" => "list", "v" => Enum.map(v, &encode_node/1)}

  defp encode_node(v) when is_map(v),
    do: %{"t" => "map", "v" => Map.new(v, fn {k, x} -> {k, encode_node(x)} end)}

  defp read(_, depth, count) when depth > 32 or count < 1, do: invalid()
  defp read(%{"t" => "null"} = m, _, n) when map_size(m) == 1, do: {nil, n - 1}

  defp read(%{"t" => "bool", "v" => v} = m, _, n) when map_size(m) == 2 and is_boolean(v),
    do: {v, n - 1}

  defp read(%{"t" => "text", "v" => v} = m, _, n) when map_size(m) == 2 and is_binary(v),
    do: {v, n - 1}

  defp read(%{"t" => "float", "v" => v} = m, _, n) when map_size(m) == 2 and is_float(v),
    do: {v, n - 1}

  defp read(%{"t" => "float", "v" => v} = m, _, n) when map_size(m) == 2 and is_integer(v) do
    try do
      {v * 1.0, n - 1}
    rescue
      ArithmeticError -> invalid()
    end
  end

  defp read(%{"t" => "int", "v" => v} = m, _, n)
       when map_size(m) == 2 and is_binary(v) and byte_size(v) in 1..79 do
    case Integer.parse(v) do
      {i, ""} -> if Integer.to_string(i) == v, do: {i, n - 1}, else: invalid()
      _ -> invalid()
    end
  end

  defp read(%{"t" => "bytes", "v" => v} = m, _, n)
       when map_size(m) == 2 and is_binary(v) and byte_size(v) <= 1_398_104 do
    case Base.decode64(v) do
      {:ok, bin} -> if Base.encode64(bin) == v, do: {{:bytes, bin}, n - 1}, else: invalid()
      :error -> invalid()
    end
  end

  defp read(%{"t" => "list", "v" => v} = m, depth, n) when map_size(m) == 2 and is_list(v),
    do: read_list(v, depth + 1, n - 1, [])

  defp read(%{"t" => "map", "v" => v} = m, depth, n) when map_size(m) == 2 and is_map(v) do
    Enum.reduce(v, {%{}, n - 1}, fn
      {key, val}, {acc, left} when is_binary(key) ->
        {val, left} = read(val, depth + 1, left - 1)
        {Map.put(acc, key, val), left}

      _, _ ->
        invalid()
    end)
  end

  defp read(%{"t" => "handle", "route" => r, "scope_id" => s, "id" => id, "kind" => k} = m, _, n)
       when map_size(m) == 5 do
    case r do
      %{"authority" => a, "pool" => p, "epoch" => e, "slot" => slot, "generation" => g}
      when map_size(r) == 5 ->
        route = %Route{authority: a, pool: p, epoch: e, slot: slot, generation: g}
        {%Handle{route: route, scope_id: s, id: id, kind: k}, n - 1}

      _ ->
        invalid()
    end
  end

  defp read(%{"t" => "ext", "ns" => ns, "version" => version, "v" => v} = m, depth, n)
       when map_size(m) == 4 do
    {v, left} = read(v, depth + 1, n - 1)
    {{:extension, ns, version, v}, left}
  end

  defp read(_, _, _), do: invalid()
  defp read_list([], _, n, acc), do: {Enum.reverse(acc), n}

  defp read_list([head | tail], depth, n, acc) do
    {value, left} = read(head, depth, n)
    read_list(tail, depth, left, [value | acc])
  end

  defp read_list(_, _, _, _), do: invalid()
  defp invalid, do: throw(:invalid_wire_value)
end
