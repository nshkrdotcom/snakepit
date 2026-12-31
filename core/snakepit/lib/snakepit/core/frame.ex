defmodule Snakepit.Core.Frame do
  @moduledoc "Strict serial guest framing with bounded metadata and contiguous raw byte slices."
  @cap 8_388_608
  @meta 1_048_576
  @json_limit 7 * @meta
  @walk_limit 2 * @meta
  @max_json_nodes 131_072
  @max_json_depth 112
  @methods ~w(hello invoke renew close cancel settlement)
  @handle ~w(authority_id authority_epoch domain_id domain_epoch scope_id scope_generation owner_id id kind)

  def encode(message) do
    true = root?(message)
    :ok = context(message, linked: true)
    {value, {{size, parts}, _}} = walk(message, {{0, []}, @walk_limit}, &pack/2, 0)
    json = JSON.encode!(value)
    len = byte_size(json)
    total = 4 + len + size
    true = len in 1..@json_limit and total in 5..@cap
    IO.iodata_to_binary([<<total::32, len::32>>, json, Enum.reverse(parts)])
  end

  defp pack(data, {offset, acc})
       when is_binary(data) and byte_size(data) <= @meta and offset + byte_size(data) <= @cap do
    {%{"offset" => offset, "length" => byte_size(data)}, {offset + byte_size(data), [data | acc]}}
  end

  defp unpack(%{"offset" => offset, "length" => len} = d, {offset, raw})
       when map_size(d) == 2 and is_integer(offset) and offset >= 0 and
              is_integer(len) and len in 0..@meta do
    <<data::binary-size(^len), tail::binary>> = raw
    {data, {offset + len, tail}}
  end

  defp walk(value, {acc, budget}, fun, depth) do
    true = depth <= 112 and budget > 0
    node(value, {acc, budget - 1}, fun, depth)
  end

  defp node(m, {acc, budget}, fun, depth) when is_map(m) do
    true = Enum.all?(Map.keys(m), &text?(&1, @meta, 0))
    budget = budget - Enum.sum(Enum.map(Map.keys(m), &byte_size/1))
    true = budget >= 0

    if m["type"] == "bytes" do
      true = fields?(m, ~w(type value))
      {data, next} = fun.(Map.fetch!(m, "value"), acc)
      {%{"type" => "bytes", "value" => data}, {next, budget}}
    else
      {items, next} =
        Enum.map_reduce(Enum.sort(m), {acc, budget}, fn {key, value}, state ->
          {item, state} = walk(value, state, fun, depth + 1)
          {{key, item}, state}
        end)

      {Map.new(items), next}
    end
  end

  defp node(values, {_, budget} = state, fun, depth) when is_list(values) do
    true = length(values) <= budget
    Enum.map_reduce(values, state, &walk(&1, &2, fun, depth + 1))
  end

  defp node(value, {acc, budget}, _, _) when is_binary(value) do
    true = text?(value, @meta, 0) and byte_size(value) <= budget
    {value, {acc, budget - byte_size(value)}}
  end

  defp node(value, state, _, _) when is_integer(value) do
    true = value in -9_223_372_036_854_775_808..18_446_744_073_709_551_615
    {value, state}
  end

  defp node(value, state, _, _) when is_float(value) do
    true = finite?(value)
    {value, state}
  end

  defp node(value, state, _, _) when is_boolean(value) or is_nil(value), do: {value, state}

  def decode(data, opts \\ []) do
    true = is_binary(data) and byte_size(data) in 9..(@cap + 4)
    <<size::32, n::32, json::binary-size(n), tail::binary>> = data
    true = size == byte_size(data) - 4 and size in 5..@cap and n in 1..@json_limit

    {%{} = value, _, ""} = decode_bounded_json(json)

    {result, {{_, ""}, _}} = walk(value, {{0, tail}, @walk_limit}, &unpack/2, 0)
    true = root?(result)
    :ok = context(result, opts)
    {:ok, result}
  rescue
    _ -> :error
  catch
    :throw, :json_budget -> :error
  end

  # Enforce depth, cumulative node count, UTF-8 text byte budget, and duplicate
  # keys during streaming JSON parsing before materializing an untrusted tree.
  defp decode_bounded_json(json) do
    # 1 = current container depth, 2 = cumulative JSON nodes, 3 = cumulative UTF-8 text bytes
    ctr = :atomics.new(3, signed: true)
    :atomics.put(ctr, 1, 0)
    :atomics.put(ctr, 2, 0)
    :atomics.put(ctr, 3, 0)

    charge_node = fn ->
      if :atomics.add_get(ctr, 2, 1) > @max_json_nodes, do: throw(:json_budget)
    end

    charge_text = fn raw ->
      len = byte_size(raw)

      if len > @meta or :atomics.add_get(ctr, 3, len) > @walk_limit,
        do: throw(:json_budget)

      raw
    end

    :json.decode(json, nil, %{
      null: nil,
      integer: fn raw ->
        charge_node.()
        metadata_integer(raw)
      end,
      string: fn raw ->
        charge_node.()
        charge_text.(raw)
      end,
      array_start: fn _acc ->
        charge_node.()
        if :atomics.add_get(ctr, 1, 1) > @max_json_depth + 1, do: throw(:json_budget)
        []
      end,
      array_push: fn elem, list ->
        if is_boolean(elem) or is_nil(elem) or is_float(elem), do: charge_node.()
        if is_float(elem) and not finite?(elem), do: throw(:json_budget)
        [elem | list]
      end,
      array_finish: fn list, acc ->
        :atomics.sub(ctr, 1, 1)
        {:lists.reverse(list), acc}
      end,
      object_start: fn _acc ->
        charge_node.()
        if :atomics.add_get(ctr, 1, 1) > @max_json_depth + 1, do: throw(:json_budget)
        %{}
      end,
      object_push: fn key, item, map ->
        if Map.has_key?(map, key), do: throw(:json_budget)
        if is_boolean(item) or is_nil(item) or is_float(item), do: charge_node.()
        if is_float(item) and not finite?(item), do: throw(:json_budget)
        Map.put(map, key, item)
      end,
      object_finish: fn map, acc ->
        :atomics.sub(ctr, 1, 1)
        {map, acc}
      end
    })
  end

  defp metadata_integer(raw) when byte_size(raw) <= 20 do
    value = String.to_integer(raw)
    true = value in -9_223_372_036_854_775_808..18_446_744_073_709_551_615
    value
  end

  defp fields?(map, keys),
    do: is_map(map) and map_size(map) == length(keys) and Enum.all?(keys, &Map.has_key?(map, &1))

  defp text?(value, maximum, minimum),
    do: is_binary(value) and byte_size(value) in minimum..maximum and String.valid?(value)

  defp identity?(value),
    do:
      is_binary(value) and value != String.duplicate("0", 32) and
        Regex.match?(~r/\A[0-9a-f]{32}\z/, value)

  defp finite?(value) do
    <<_::1, exponent::11, _::52>> = <<value::float-64>>
    exponent != 2047
  end

  defp typed?(_, _, depth) when depth > 32, do: false
  defp typed?(%{"type" => "null"} = value, _, _), do: fields?(value, ["type"])

  defp typed?(%{"type" => "extension"} = value, handles, depth) do
    fields?(value, ~w(type namespace name value)) and
      text?(value["namespace"], 256, 1) and text?(value["name"], 256, 1) and
      typed?(value["value"], handles, depth + 1)
  end

  defp typed?(%{"type" => kind, "value" => child} = value, handles, depth) do
    fields?(value, ~w(type value)) and
      typed_child?(kind, child, handles, depth)
  end

  defp typed?(_, _, _), do: false

  defp typed_child?("boolean", child, _, _), do: is_boolean(child)

  defp typed_child?("integer", child, _, _),
    do: text?(child, 4096, 1) and Regex.match?(~r/\A(?:0|-?[1-9][0-9]*)\z/, child)

  defp typed_child?("float", child, _, _), do: is_float(child) and finite?(child)
  defp typed_child?("string", child, _, _), do: text?(child, @meta, 0)
  defp typed_child?("bytes", child, _, _), do: is_binary(child) and byte_size(child) <= @meta

  defp typed_child?("list", child, handles, depth),
    do:
      is_list(child) and length(child) <= 10_000 and
        Enum.all?(child, &typed?(&1, handles, depth + 1))

  defp typed_child?("map", child, handles, depth), do: pairs?(child, handles, depth)
  defp typed_child?("handle", child, handles, _), do: handles and handle?(child)
  defp typed_child?(_, _, _, _), do: false

  defp pairs?(pairs, handles, depth) when is_list(pairs) and length(pairs) <= 10_000 do
    Enum.all?(pairs, fn
      [key, value] -> text?(key, @meta, 0) and typed?(value, handles, depth + 1)
      _ -> false
    end) and length(Enum.uniq_by(pairs, &hd/1)) == length(pairs)
  end

  defp pairs?(_, _, _), do: false

  defp handle?(value) do
    fields?(value, @handle) and
      Enum.all?(~w(authority_id domain_id owner_id kind), &text?(value[&1], 256, 1)) and
      Enum.all?(~w(authority_epoch domain_epoch scope_id id), &identity?(value[&1])) and
      is_integer(value["scope_generation"]) and value["scope_generation"] in 0..4_294_967_295
  end

  defp charge(depth, {items, bytes}, extra) do
    true = depth <= 32 and items + 1 <= 10_000 and bytes + extra <= @meta
    {items + 1, bytes + extra}
  end

  defp portable_budget(%{"type" => kind} = value, depth, state) do
    child = value["value"]

    extra =
      payload_bytes(kind, child, value)

    next = charge(depth, state, extra)

    case kind do
      "extension" ->
        portable_budget(child, depth + 1, next)

      "list" ->
        Enum.reduce(child, next, &portable_budget(&1, depth + 1, &2))

      "map" ->
        Enum.reduce(child, next, fn [key, item], acc ->
          portable_budget(item, depth + 1, charge(depth + 1, acc, byte_size(key)))
        end)

      _ ->
        next
    end
  end

  defp payload_bytes(kind, child, value) do
    case kind do
      "boolean" ->
        1

      "float" ->
        8

      "integer" ->
        if byte_size(child) <= 20 and
             String.to_integer(child) in -9_223_372_036_854_775_808..9_223_372_036_854_775_807,
           do: 8,
           else: byte_size(child)

      kind when kind in ["string", "bytes"] ->
        byte_size(child)

      "extension" ->
        byte_size(value["namespace"]) + byte_size(value["name"])

      _ ->
        0
    end
  end

  defp portable?(value) do
    portable_budget(value, 0, {0, 0})
    true
  rescue
    _ -> false
  end

  defp error?(value) do
    fields?(value, ~w(code message details)) and text?(value["code"], 256, 1) and
      text?(value["message"], 4096, 0) and is_map(value["details"]) and
      value["details"]["type"] == "map" and typed?(value["details"], false, 0) and
      portable?(value["details"])
  end

  defp root?(%{"type" => _} = value), do: typed?(value, true, 0)

  defp root?(%{"protocol" => 2, "method" => method, "call_id" => call} = value)
       when method in @methods do
    identity?(call) and
      case {value["kind"], value["status"]} do
        {"request", nil} ->
          fields?(value, ~w(protocol kind method call_id body)) and is_map(value["body"])

        {"reply", "ok"} ->
          fields?(value, ~w(protocol kind method call_id status body)) and is_map(value["body"])

        {"reply", status} when status in ["rejected", "unknown"] ->
          fields?(value, ~w(protocol kind method call_id status error)) and error?(value["error"])

        _ ->
          false
      end
  end

  defp root?(_), do: false

  defp context(%{"method" => "hello", "body" => body} = message, opts) do
    ttl =
      Map.fetch!(body, if(message["kind"] == "request", do: "session_ttl_ms", else: "lease_ms"))

    case body["session_lifetime"] do
      "linked" -> true = opts[:linked] == true and is_nil(ttl)
      "lease" -> true = ttl in 300..300_000
    end

    if request = opts[:request] do
      keys =
        ~w(worker_id authority_epoch domain_epoch release_id deployment_sha256 session_lifetime)

      true =
        request["call_id"] == message["call_id"] and
          Enum.all?(keys, &(Map.has_key?(body, &1) and Map.has_key?(request["body"], &1))) and
          Map.take(request["body"], keys) == Map.take(body, keys)
    end

    :ok
  end

  defp context(_, _), do: :ok

  def feed(buffer, chunk, opts \\ [])

  def feed(buffer, chunk, opts)
      when is_binary(buffer) and is_binary(chunk) and byte_size(buffer) <= @cap + 4 and
             byte_size(chunk) <= @cap + 4,
      do: split(buffer <> chunk, opts, [])

  def feed(_, _, _), do: :error
  defp split(<<size::32, _::binary>>, _, _) when size not in 5..@cap, do: :error

  defp split(<<size::32, body::binary-size(size), rest::binary>>, opts, acc) do
    with {:ok, message} <- decode(<<size::32, body::binary>>, opts),
         do: split(rest, opts, [message | acc])
  end

  defp split(rest, _, acc), do: {:ok, Enum.reverse(acc), rest}
end
