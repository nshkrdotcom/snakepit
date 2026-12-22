defmodule Snakepit.Core.PG2 do
  @moduledoc "PG2 length framing with bounded metadata and contiguous raw byte slices."
  @cap 8_388_608
  @meta 1_048_576

  def encode(message) do
    {value, {size, parts}} = walk(message, {0, []}, &pack/2, 0)
    json = JSON.encode!(value)
    len = byte_size(json)
    total = 4 + len + size
    true = len <= @meta and total <= @cap
    IO.iodata_to_binary([<<total::32, len::32>>, json, Enum.reverse(parts)])
  end

  defp pack(data, {offset, acc})
       when is_binary(data) and byte_size(data) <= @meta and offset + byte_size(data) <= @cap do
    {%{"offset" => offset, "length" => byte_size(data)}, {offset + byte_size(data), [data | acc]}}
  end

  defp unpack(%{"offset" => offset, "length" => len} = d, {offset, raw})
       when map_size(d) == 2 and is_integer(len) and len in 0..@meta do
    <<data::binary-size(^len), tail::binary>> = raw
    {data, {offset + len, tail}}
  end

  defp walk(_, _, _, depth) when depth > 64, do: raise(ArgumentError)

  defp walk(%{"type" => "bytes"} = m, acc, fun, _) do
    true = map_size(m) == 2
    {data, next} = fun.(Map.fetch!(m, "value"), acc)
    {%{"type" => "bytes", "value" => data}, next}
  end

  defp walk(m, acc, fun, d) when is_map(m) do
    {items, next} =
      Enum.map_reduce(Enum.sort(m), acc, fn {k, v}, a ->
        {item, n} = walk(v, a, fun, d + 1)
        {{k, item}, n}
      end)

    {Map.new(items), next}
  end

  defp walk(l, acc, fun, d) when is_list(l),
    do: Enum.map_reduce(l, acc, &walk(&1, &2, fun, d + 1))

  defp walk(v, a, _, _), do: {v, a}

  def decode(data, opts \\ []) do
    <<size::32, n::32, json::binary-size(n), tail::binary>> = data
    true = size == byte_size(data) - 4 and size <= @cap and n in 1..@meta

    {%{} = value, _, ""} =
      :json.decode(json, nil, %{
        null: nil,
        object_start: fn _ -> %{} end,
        object_push: fn k, v, m ->
          false = Map.has_key?(m, k)
          Map.put(m, k, v)
        end,
        object_finish: fn m, a -> {m, a} end
      })

    {result, {_, ""}} = walk(value, {0, tail}, &unpack/2, 0)
    :ok = validate(result, opts)
    {:ok, result}
  rescue
    _ -> :error
  end

  defp validate(%{"protocol" => 2, "method" => "hello", "body" => b} = m, opts) do
    ttl = Map.fetch!(b, if(m["kind"] == "request", do: "session_ttl_ms", else: "lease_ms"))

    case b["session_lifetime"] do
      "linked" -> true = opts[:linked] == true and is_nil(ttl)
      "lease" -> true = ttl in 300..300_000
    end

    if req = opts[:request] do
      keys =
        ~w(worker_id authority_epoch domain_epoch release_id deployment_sha256 session_lifetime)

      true = req["call_id"] == m["call_id"] and Map.take(req["body"], keys) == Map.take(b, keys)
    end

    :ok
  end

  defp validate(%{"protocol" => 2, "method" => _}, _), do: :ok
  defp validate(%{"type" => _}, _), do: :ok

  def feed(buffer, chunk, opts \\ [])
      when byte_size(buffer) <= @cap + 4 and byte_size(chunk) <= @cap + 4,
      do: split(buffer <> chunk, opts, [])

  defp split(<<size::32, _::binary>>, _, _) when size not in 5..@cap, do: :error

  defp split(<<size::32, body::binary-size(size), rest::binary>>, opts, acc) do
    with {:ok, msg} <- decode(<<size::32, body::binary>>, opts),
         do: split(rest, opts, [msg | acc])
  end

  defp split(rest, _, acc), do: {:ok, Enum.reverse(acc), rest}
end
