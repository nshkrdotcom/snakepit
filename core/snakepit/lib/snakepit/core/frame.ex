defmodule Snakepit.Core.Frame do
  @moduledoc "Strict serial PG3 (D03 compact binary) guest framing with bounded pre-allocation."
  @cap 8_388_608
  @meta 1_048_576
  @max_nodes 131_072
  @max_text_bytes 2 * @meta
  @max_depth 112
  @max_typed_depth 32
  @magic <<"PG3", 0>>
  @protocol 4
  @i64_min -9_223_372_036_854_775_808
  @i64_max 9_223_372_036_854_775_807
  @u64_min 9_223_372_036_854_775_808
  @u64_max 18_446_744_073_709_551_615
  @methods ~w(hello invoke renew close)
  @handle ~w(authority_id authority_epoch domain_id domain_epoch scope_id scope_generation owner_id id kind)
  @slot_ident ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/
  @decimal ~r/\A(?:0|-?[1-9][0-9]*)\z/
  @hex_id ~r/\A[0-9a-f]{32}\z/

  # Envelope / generic tags
  @t_null 0x00
  @t_false 0x01
  @t_true 0x02
  @t_i64 0x03
  @t_u64 0x04
  @t_f64 0x05
  @t_str 0x06
  @t_list 0x07
  @t_obj 0x08

  # Compact typed guest value tags
  @v_null 0x10
  @v_false 0x11
  @v_true 0x12
  @v_i64 0x13
  @v_u64 0x14
  @v_bigint 0x15
  @v_f64 0x16
  @v_str 0x17
  @v_bytes 0x18
  @v_list 0x19
  @v_map 0x1A
  @v_handle 0x1B
  @v_ext 0x1C
  @v_slots 0x1D

  def codec_version, do: 3

  @doc false
  def session_limits(nil), do: %{"frame_bytes" => 32_768}
  def session_limits(selected) when is_map(selected), do: selected

  @doc false
  def body_limit(selected), do: bounds(limits: session_limits(selected)).frame_bytes

  @doc false
  def read_size(prefix, _) when is_binary(prefix) and byte_size(prefix) < 4,
    do: {:ok, 4 - byte_size(prefix)}

  def read_size(<<size::32, body::binary>>, selected) do
    remaining = size - byte_size(body)

    if size in 5..body_limit(selected) and remaining > 0,
      do: {:ok, min(remaining, 131_072)},
      else: :error
  end

  def read_size(_, _), do: :error

  defp bounds(opts) do
    selected = Keyword.get(opts, :limits, %{}) || %{}

    %{
      frame_bytes: min(@cap, Map.get(selected, "frame_bytes", @cap)),
      wire_nodes: min(@max_nodes, Map.get(selected, "wire_nodes", @max_nodes)),
      wire_depth: min(@max_depth, Map.get(selected, "wire_depth", @max_depth)),
      field_bytes: min(@meta, Map.get(selected, "metadata_field_bytes", @meta)),
      text_bytes: min(@max_text_bytes, Map.get(selected, "metadata_total_bytes", @max_text_bytes))
    }
  end

  def encode(message, opts \\ []) do
    limits = bounds(opts)
    true = root?(message)
    :ok = context(message, linked: true)
    {body, _budget} = enc_generic(message, 0, {0, 0, limits})
    total = 4 + IO.iodata_length(body)
    true = total in 5..limits.frame_bytes
    IO.iodata_to_binary([<<total::32>>, @magic, body])
  end

  @doc "Canonical generic PG3 map payload for a locally validated identity record."
  def canonical_map_payload(record) when is_map(record) and not is_struct(record) do
    true = not Map.has_key?(record, "type")
    {body, _} = enc_generic(record, 0, {0, 0, bounds([])})
    payload = IO.iodata_to_binary([@magic, body])
    true = byte_size(payload) in 1..4096
    payload
  end

  def decode(data, opts \\ []) do
    limits = bounds(opts)
    true = is_binary(data) and byte_size(data) in 9..(limits.frame_bytes + 4)
    <<size::32, @magic, payload::binary>> = data
    true = size == byte_size(data) - 4 and size in 5..limits.frame_bytes
    {result, <<>>, _budget} = dec_generic(payload, 0, {0, 0, limits})
    true = root?(result)
    :ok = context(result, opts)
    {:ok, result}
  rescue
    _ -> :error
  catch
    :throw, :frame_error -> :error
  end

  def feed(buffer, chunk, opts \\ [])

  def feed(buffer, chunk, opts)
      when is_binary(buffer) and is_binary(chunk) and byte_size(buffer) <= @cap + 4 and
             byte_size(chunk) <= @cap + 4 do
    ingress(buffer, chunk, opts, [], 0)
  end

  def feed(_, _, _), do: :error

  # Decode one bounded physical frame at a time. A legal final fragment followed
  # by another frame must not be rejected merely because their sum exceeds one
  # frame's limit. The per-turn 32-frame budget leaves bounded input for the next
  # drain, rather than allocating an unbounded list of tiny decoded messages.
  defp ingress(buffer, chunk, opts, acc, count) when count == 32 do
    remaining = buffer <> chunk

    if byte_size(remaining) <= bounds(opts).frame_bytes + 4,
      do: {:ok, Enum.reverse(acc), remaining},
      else: :error
  end

  defp ingress(buffer, chunk, opts, acc, count) when byte_size(buffer) < 4 do
    n = min(4 - byte_size(buffer), byte_size(chunk))
    <<prefix::binary-size(^n), rest::binary>> = chunk
    combined = buffer <> prefix

    if byte_size(combined) < 4,
      do: {:ok, Enum.reverse(acc), combined},
      else: ingress(combined, rest, opts, acc, count)
  end

  defp ingress(<<size::32, _::binary>> = buffer, chunk, opts, acc, count) do
    need = size + 4 - byte_size(buffer)

    cond do
      size < 5 or size > bounds(opts).frame_bytes ->
        :error

      need < 0 ->
        <<frame::binary-size(^size + 4), tail::binary>> = buffer

        case decode(frame, opts) do
          {:ok, message} -> ingress(tail, chunk, opts, [message | acc], count + 1)
          _ -> :error
        end

      true ->
        n = min(need, byte_size(chunk))
        <<prefix::binary-size(^n), rest::binary>> = chunk
        frame = buffer <> prefix

        cond do
          byte_size(frame) >= 8 and binary_part(frame, 4, 4) != @magic ->
            :error

          n < need ->
            {:ok, Enum.reverse(acc), frame}

          true ->
            case decode(frame, opts) do
              {:ok, message} -> ingress("", rest, opts, [message | acc], count + 1)
              _ -> :error
            end
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Budget helpers (identical across Elixir, Rust, and Python)
  # ---------------------------------------------------------------------------

  defp charge_nodes({nodes, text, limits}, delta) do
    next = nodes + delta
    if next > limits.wire_nodes, do: throw(:frame_error)
    {next, text, limits}
  end

  defp charge_text({nodes, text, limits}, len, max_len) do
    if len > min(max_len, limits.field_bytes), do: throw(:frame_error)
    next = text + len
    if next > limits.text_bytes, do: throw(:frame_error)
    {nodes, next, limits}
  end

  defp charge_str(budget, str, max_len \\ @meta, min_len \\ 0) do
    unless is_binary(str) and String.valid?(str), do: throw(:frame_error)
    len = byte_size(str)
    if len < min_len or len > max_len, do: throw(:frame_error)
    budget |> charge_nodes(1) |> charge_text(len, max_len)
  end

  # ---------------------------------------------------------------------------
  # Encoder
  # ---------------------------------------------------------------------------

  defp enc_generic(_, depth, {_, _, %{wire_depth: cap}}) when depth > cap, do: throw(:frame_error)
  defp enc_generic(nil, _, budget), do: {<<@t_null>>, charge_nodes(budget, 1)}
  defp enc_generic(false, _, budget), do: {<<@t_false>>, charge_nodes(budget, 1)}
  defp enc_generic(true, _, budget), do: {<<@t_true>>, charge_nodes(budget, 1)}

  defp enc_generic(n, _, budget) when is_integer(n) and n >= @i64_min and n <= @i64_max,
    do: {<<@t_i64, n::signed-big-64>>, charge_nodes(budget, 1)}

  defp enc_generic(n, _, budget) when is_integer(n) and n >= @u64_min and n <= @u64_max,
    do: {<<@t_u64, n::unsigned-big-64>>, charge_nodes(budget, 1)}

  defp enc_generic(f, _, budget) when is_float(f) do
    unless finite?(f), do: throw(:frame_error)
    {<<@t_f64, f::float-big-64>>, charge_nodes(budget, 1)}
  end

  defp enc_generic(s, _, budget) when is_binary(s) do
    budget = charge_str(budget, s)
    {[<<@t_str, byte_size(s)::32>>, s], budget}
  end

  defp enc_generic(list, depth, budget) when is_list(list) do
    len = length(list)
    budget = charge_nodes(budget, 1)
    if elem(budget, 0) + len > elem(budget, 2).wire_nodes, do: throw(:frame_error)

    {parts, budget} =
      Enum.map_reduce(list, budget, fn item, acc ->
        enc_generic(item, depth + 1, acc)
      end)

    {[<<@t_list, len::32>> | parts], budget}
  end

  defp enc_generic(map, depth, budget) when is_map(map) do
    cond do
      Map.has_key?(map, "type") and valid_slots?(map) ->
        enc_slots(map["value"], depth, budget)

      Map.has_key?(map, "type") and typed?(map, true, 0) ->
        enc_typed(map, depth, 0, budget)

      Map.get(map, "type") == "bytes" ->
        throw(:frame_error)

      true ->
        enc_object(map, depth, budget)
    end
  end

  defp enc_generic(_, _, _), do: throw(:frame_error)

  defp enc_object(map, depth, budget) do
    count = map_size(map)
    budget = charge_nodes(budget, 1)
    if elem(budget, 0) + count * 2 > elem(budget, 2).wire_nodes, do: throw(:frame_error)

    {parts, budget} =
      map
      |> Map.to_list()
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_reduce(budget, fn {k, v}, acc ->
        acc = charge_str(acc, k)
        {enc_v, acc} = enc_generic(v, depth + 1, acc)
        {[<<byte_size(k)::32>>, k, enc_v], acc}
      end)

    {[<<@t_obj, count::32>> | parts], budget}
  end

  defp enc_slots(pairs, depth, budget) do
    count = length(pairs)
    budget = charge_nodes(budget, 1)

    {parts, budget} =
      Enum.map_reduce(pairs, budget, fn [name, val], acc ->
        acc = charge_str(acc, name, 64, 1)
        {enc_v, acc} = enc_typed(val, depth + 1, 0, acc)
        {[<<byte_size(name)::32>>, name, enc_v], acc}
      end)

    {[<<@v_slots, count::32>> | parts], budget}
  end

  defp enc_typed(_, depth, tdepth, {_, _, %{wire_depth: cap}})
       when depth > cap or tdepth > @max_typed_depth,
       do: throw(:frame_error)

  defp enc_typed(%{"type" => "null"}, _, _, budget),
    do: {<<@v_null>>, charge_nodes(budget, 1)}

  defp enc_typed(%{"type" => "boolean", "value" => false}, _, _, budget),
    do: {<<@v_false>>, charge_nodes(budget, 1)}

  defp enc_typed(%{"type" => "boolean", "value" => true}, _, _, budget),
    do: {<<@v_true>>, charge_nodes(budget, 1)}

  defp enc_typed(%{"type" => "integer", "value" => digits}, _, _, budget) do
    if byte_size(digits) <= 20 do
      n = String.to_integer(digits)

      cond do
        n >= @i64_min and n <= @i64_max ->
          {<<@v_i64, n::signed-big-64>>, charge_nodes(budget, 1)}

        n >= @u64_min and n <= @u64_max ->
          {<<@v_u64, n::unsigned-big-64>>, charge_nodes(budget, 1)}

        true ->
          budget = budget |> charge_nodes(1) |> charge_text(byte_size(digits), 4096)
          {[<<@v_bigint, byte_size(digits)::32>>, digits], budget}
      end
    else
      budget = budget |> charge_nodes(1) |> charge_text(byte_size(digits), 4096)
      {[<<@v_bigint, byte_size(digits)::32>>, digits], budget}
    end
  end

  defp enc_typed(%{"type" => "float", "value" => f}, _, _, budget),
    do: {<<@v_f64, f::float-big-64>>, charge_nodes(budget, 1)}

  defp enc_typed(%{"type" => "string", "value" => s}, _, _, budget) do
    budget = charge_str(budget, s)
    {[<<@v_str, byte_size(s)::32>>, s], budget}
  end

  defp enc_typed(%{"type" => "bytes", "value" => b}, _, _, budget) do
    budget = charge_nodes(budget, 1)
    {[<<@v_bytes, byte_size(b)::32>>, b], budget}
  end

  defp enc_typed(%{"type" => "list", "value" => items}, depth, tdepth, budget) do
    count = length(items)
    budget = charge_nodes(budget, 1)

    {parts, budget} =
      Enum.map_reduce(items, budget, fn item, acc ->
        enc_typed(item, depth + 1, tdepth + 1, acc)
      end)

    {[<<@v_list, count::32>> | parts], budget}
  end

  defp enc_typed(%{"type" => "map", "value" => pairs}, depth, tdepth, budget) do
    count = length(pairs)
    budget = charge_nodes(budget, 1)

    {parts, budget} =
      Enum.map_reduce(pairs, budget, fn [k, v], acc ->
        acc = charge_str(acc, k)
        {enc_v, acc} = enc_typed(v, depth + 1, tdepth + 1, acc)
        {[<<byte_size(k)::32>>, k, enc_v], acc}
      end)

    {[<<@v_map, count::32>> | parts], budget}
  end

  defp enc_typed(%{"type" => "handle", "value" => h}, _, _, budget) do
    auth_id = h["authority_id"]
    dom_id = h["domain_id"]
    owner_id = h["owner_id"]
    kind = h["kind"]

    budget =
      budget
      |> charge_nodes(10)
      |> charge_text(byte_size(auth_id), 256)
      |> charge_text(byte_size(dom_id), 256)
      |> charge_text(byte_size(owner_id), 256)
      |> charge_text(byte_size(kind), 256)

    data = [
      <<@v_handle, byte_size(auth_id)::32>>,
      auth_id,
      Base.decode16!(h["authority_epoch"], case: :lower),
      <<byte_size(dom_id)::32>>,
      dom_id,
      Base.decode16!(h["domain_epoch"], case: :lower),
      Base.decode16!(h["scope_id"], case: :lower),
      <<h["scope_generation"]::unsigned-big-32, byte_size(owner_id)::32>>,
      owner_id,
      Base.decode16!(h["id"], case: :lower),
      <<byte_size(kind)::32>>,
      kind
    ]

    {data, budget}
  end

  defp enc_typed(
         %{"type" => "extension", "namespace" => ns, "name" => name, "value" => child},
         depth,
         tdepth,
         budget
       ) do
    budget =
      budget
      |> charge_nodes(3)
      |> charge_text(byte_size(ns), 256)
      |> charge_text(byte_size(name), 256)

    {enc_c, budget} = enc_typed(child, depth + 1, tdepth + 1, budget)
    {[<<@v_ext, byte_size(ns)::32>>, ns, <<byte_size(name)::32>>, name, enc_c], budget}
  end

  # ---------------------------------------------------------------------------
  # Decoder (strict pre-allocation checks on every container & string)
  # ---------------------------------------------------------------------------

  defp dec_generic(_, depth, {_, _, %{wire_depth: cap}}) when depth > cap, do: throw(:frame_error)

  defp dec_generic(<<@t_null, rest::binary>>, _, budget),
    do: {nil, rest, charge_nodes(budget, 1)}

  defp dec_generic(<<@t_false, rest::binary>>, _, budget),
    do: {false, rest, charge_nodes(budget, 1)}

  defp dec_generic(<<@t_true, rest::binary>>, _, budget),
    do: {true, rest, charge_nodes(budget, 1)}

  defp dec_generic(<<@t_i64, n::signed-big-64, rest::binary>>, _, budget),
    do: {n, rest, charge_nodes(budget, 1)}

  defp dec_generic(<<@t_u64, n::unsigned-big-64, rest::binary>>, _, budget)
       when n >= @u64_min,
       do: {n, rest, charge_nodes(budget, 1)}

  defp dec_generic(<<@t_f64, bits::binary-size(8), rest::binary>>, _, budget) do
    f = decode_f64!(bits)
    {f, rest, charge_nodes(budget, 1)}
  end

  defp dec_generic(<<@t_str, len::32, s::binary-size(len), rest::binary>>, _, budget)
       when len <= @meta do
    budget = charge_str(budget, s)
    {s, rest, budget}
  end

  defp dec_generic(<<@t_list, count::32, rest::binary>>, depth, budget) do
    budget = charge_nodes(budget, 1)

    if count > byte_size(rest) or elem(budget, 0) + count > elem(budget, 2).wire_nodes,
      do: throw(:frame_error)

    dec_generic_list(count, rest, depth + 1, budget, [])
  end

  defp dec_generic(<<@t_obj, count::32, rest::binary>>, depth, budget) do
    budget = charge_nodes(budget, 1)

    if count * 5 > byte_size(rest) or elem(budget, 0) + count * 2 > elem(budget, 2).wire_nodes,
      do: throw(:frame_error)

    {map, rest, budget} = dec_generic_obj(count, rest, depth + 1, budget, nil, %{})

    if Map.has_key?(map, "type") and
         (map["type"] == "bytes" or typed?(map, true, 0) or valid_slots?(map)) do
      throw(:frame_error)
    end

    {map, rest, budget}
  end

  defp dec_generic(<<@v_slots, count::32, rest::binary>>, depth, budget) when count <= 64 do
    budget = charge_nodes(budget, 1)

    if count * 6 > byte_size(rest) or elem(budget, 0) + count * 2 > elem(budget, 2).wire_nodes,
      do: throw(:frame_error)

    {pairs, rest, budget} = dec_slots(count, rest, depth + 1, budget, nil, [])
    {%{"type" => "slots", "value" => pairs}, rest, budget}
  end

  defp dec_generic(<<tag, _::binary>> = bin, depth, budget) when tag in @v_null..@v_ext do
    dec_typed(bin, depth, 0, budget)
  end

  defp dec_generic(_, _, _), do: throw(:frame_error)

  defp dec_generic_list(0, rest, _, budget, acc), do: {:lists.reverse(acc), rest, budget}

  defp dec_generic_list(n, bin, depth, budget, acc) do
    {val, rest, budget} = dec_generic(bin, depth, budget)
    dec_generic_list(n - 1, rest, depth, budget, [val | acc])
  end

  defp dec_generic_obj(0, rest, _, budget, _, acc), do: {acc, rest, budget}

  defp dec_generic_obj(
         n,
         <<klen::32, key::binary-size(klen), rest::binary>>,
         depth,
         budget,
         prev,
         acc
       )
       when klen <= @meta do
    if prev != nil and key <= prev, do: throw(:frame_error)
    budget = charge_str(budget, key)
    {val, rest, budget} = dec_generic(rest, depth, budget)
    dec_generic_obj(n - 1, rest, depth, budget, key, Map.put(acc, key, val))
  end

  defp dec_generic_obj(_, _, _, _, _, _), do: throw(:frame_error)

  defp dec_slots(0, rest, _, budget, _, acc), do: {:lists.reverse(acc), rest, budget}

  defp dec_slots(
         n,
         <<klen::32, name::binary-size(klen), rest::binary>>,
         depth,
         budget,
         prev,
         acc
       )
       when klen in 1..64 do
    if prev != nil and name <= prev, do: throw(:frame_error)
    unless Regex.match?(@slot_ident, name), do: throw(:frame_error)
    budget = budget |> charge_nodes(1) |> charge_text(klen, 64)
    {val, rest, budget} = dec_typed(rest, depth, 0, budget)
    dec_slots(n - 1, rest, depth, budget, name, [[name, val] | acc])
  end

  defp dec_slots(_, _, _, _, _, _), do: throw(:frame_error)

  defp dec_typed(_, depth, tdepth, {_, _, %{wire_depth: cap}})
       when depth > cap or tdepth > @max_typed_depth,
       do: throw(:frame_error)

  defp dec_typed(<<@v_null, rest::binary>>, _, _, budget),
    do: {%{"type" => "null"}, rest, charge_nodes(budget, 1)}

  defp dec_typed(<<@v_false, rest::binary>>, _, _, budget),
    do: {%{"type" => "boolean", "value" => false}, rest, charge_nodes(budget, 1)}

  defp dec_typed(<<@v_true, rest::binary>>, _, _, budget),
    do: {%{"type" => "boolean", "value" => true}, rest, charge_nodes(budget, 1)}

  defp dec_typed(<<@v_i64, n::signed-big-64, rest::binary>>, _, _, budget),
    do: {%{"type" => "integer", "value" => Integer.to_string(n)}, rest, charge_nodes(budget, 1)}

  defp dec_typed(<<@v_u64, n::unsigned-big-64, rest::binary>>, _, _, budget)
       when n >= @u64_min,
       do:
         {%{"type" => "integer", "value" => Integer.to_string(n)}, rest, charge_nodes(budget, 1)}

  defp dec_typed(<<@v_bigint, len::32, digits::binary-size(len), rest::binary>>, _, _, budget)
       when len in 1..4096 do
    unless Regex.match?(@decimal, digits), do: throw(:frame_error)

    if len <= 20 do
      n = String.to_integer(digits)
      if n >= @i64_min and n <= @u64_max, do: throw(:frame_error)
    end

    budget = budget |> charge_nodes(1) |> charge_text(len, 4096)
    {%{"type" => "integer", "value" => digits}, rest, budget}
  end

  defp dec_typed(<<@v_f64, bits::binary-size(8), rest::binary>>, _, _, budget) do
    f = decode_f64!(bits)
    {%{"type" => "float", "value" => f}, rest, charge_nodes(budget, 1)}
  end

  defp dec_typed(<<@v_str, len::32, s::binary-size(len), rest::binary>>, _, _, budget)
       when len <= @meta do
    budget = charge_str(budget, s)
    {%{"type" => "string", "value" => s}, rest, budget}
  end

  defp dec_typed(<<@v_bytes, len::32, b::binary-size(len), rest::binary>>, _, _, budget)
       when len <= @meta do
    {%{"type" => "bytes", "value" => b}, rest, charge_nodes(budget, 1)}
  end

  defp dec_typed(<<@v_list, count::32, rest::binary>>, depth, tdepth, budget)
       when count <= 10_000 do
    budget = charge_nodes(budget, 1)

    if count > byte_size(rest) or elem(budget, 0) + count > elem(budget, 2).wire_nodes,
      do: throw(:frame_error)

    {items, rest, budget} = dec_typed_list(count, rest, depth + 1, tdepth + 1, budget, [])
    {%{"type" => "list", "value" => items}, rest, budget}
  end

  defp dec_typed(<<@v_map, count::32, rest::binary>>, depth, tdepth, budget)
       when count <= 10_000 do
    budget = charge_nodes(budget, 1)

    if count * 5 > byte_size(rest) or elem(budget, 0) + count * 2 > elem(budget, 2).wire_nodes,
      do: throw(:frame_error)

    {pairs, rest, budget} =
      dec_typed_map(count, rest, depth + 1, tdepth + 1, budget, MapSet.new(), [])

    {%{"type" => "map", "value" => pairs}, rest, budget}
  end

  defp dec_typed(
         <<@v_handle, alen::32, auth_id::binary-size(alen), auth_ep::binary-size(16), dlen::32,
           dom_id::binary-size(dlen), dom_ep::binary-size(16), scope_id::binary-size(16),
           scope_gen::unsigned-big-32, olen::32, owner_id::binary-size(olen), id::binary-size(16),
           klen::32, kind::binary-size(klen), rest::binary>>,
         _,
         _,
         budget
       )
       when alen in 1..256 and dlen in 1..256 and olen in 1..256 and klen in 1..256 do
    zero = <<0::128>>

    if auth_ep == zero or dom_ep == zero or scope_id == zero or id == zero or
         not String.valid?(auth_id) or not String.valid?(dom_id) or
         not String.valid?(owner_id) or not String.valid?(kind) do
      throw(:frame_error)
    end

    budget =
      budget
      |> charge_nodes(10)
      |> charge_text(alen, 256)
      |> charge_text(dlen, 256)
      |> charge_text(olen, 256)
      |> charge_text(klen, 256)

    handle = %{
      "type" => "handle",
      "value" => %{
        "authority_id" => auth_id,
        "authority_epoch" => Base.encode16(auth_ep, case: :lower),
        "domain_id" => dom_id,
        "domain_epoch" => Base.encode16(dom_ep, case: :lower),
        "scope_id" => Base.encode16(scope_id, case: :lower),
        "scope_generation" => scope_gen,
        "owner_id" => owner_id,
        "id" => Base.encode16(id, case: :lower),
        "kind" => kind
      }
    }

    {handle, rest, budget}
  end

  defp dec_typed(
         <<@v_ext, nslen::32, ns::binary-size(nslen), nlen::32, name::binary-size(nlen),
           rest::binary>>,
         depth,
         tdepth,
         budget
       )
       when nslen in 1..256 and nlen in 1..256 do
    unless String.valid?(ns) and String.valid?(name), do: throw(:frame_error)

    budget =
      budget
      |> charge_nodes(3)
      |> charge_text(nslen, 256)
      |> charge_text(nlen, 256)

    {child, rest, budget} = dec_typed(rest, depth + 1, tdepth + 1, budget)
    {%{"type" => "extension", "namespace" => ns, "name" => name, "value" => child}, rest, budget}
  end

  defp dec_typed(_, _, _, _), do: throw(:frame_error)

  defp dec_typed_list(0, rest, _, _, budget, acc), do: {:lists.reverse(acc), rest, budget}

  defp dec_typed_list(n, bin, depth, tdepth, budget, acc) do
    {val, rest, budget} = dec_typed(bin, depth, tdepth, budget)
    dec_typed_list(n - 1, rest, depth, tdepth, budget, [val | acc])
  end

  defp dec_typed_map(0, rest, _, _, budget, _, acc), do: {:lists.reverse(acc), rest, budget}

  defp dec_typed_map(
         n,
         <<klen::32, key::binary-size(klen), rest::binary>>,
         depth,
         tdepth,
         budget,
         seen,
         acc
       )
       when klen <= @meta do
    if MapSet.member?(seen, key), do: throw(:frame_error)
    budget = charge_str(budget, key)
    {val, rest, budget} = dec_typed(rest, depth, tdepth, budget)

    dec_typed_map(n - 1, rest, depth, tdepth, budget, MapSet.put(seen, key), [[key, val] | acc])
  end

  defp dec_typed_map(_, _, _, _, _, _, _), do: throw(:frame_error)

  defp decode_f64!(<<_::1, 2047::11, _::52>>), do: throw(:frame_error)
  defp decode_f64!(<<f::float-big-64>>), do: f

  # ---------------------------------------------------------------------------
  # Structural & semantic validators
  # ---------------------------------------------------------------------------

  defp fields?(map, keys),
    do: is_map(map) and map_size(map) == length(keys) and Enum.all?(keys, &Map.has_key?(map, &1))

  defp text?(value, maximum, minimum),
    do: is_binary(value) and byte_size(value) in minimum..maximum and String.valid?(value)

  defp identity?(value),
    do:
      is_binary(value) and value != String.duplicate("0", 32) and
        Regex.match?(@hex_id, value)

  defp finite?(value) do
    <<_::1, exponent::11, _::52>> = <<value::float-64>>
    exponent != 2047
  end

  defp valid_slots?(%{"type" => "slots", "value" => pairs} = m)
       when is_list(pairs) and length(pairs) <= 64 do
    fields?(m, ~w(type value)) and valid_slot_pairs?(pairs, nil)
  end

  defp valid_slots?(_), do: false

  defp valid_slot_pairs?([], _), do: true

  defp valid_slot_pairs?([[name, val] | rest], prev)
       when is_binary(name) and byte_size(name) in 1..64 do
    (prev == nil or name > prev) and Regex.match?(@slot_ident, name) and
      typed?(val, true, 0) and valid_slot_pairs?(rest, name)
  end

  defp valid_slot_pairs?(_, _), do: false

  defp typed?(_, _, depth) when depth > @max_typed_depth, do: false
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
    do: text?(child, 4096, 1) and Regex.match?(@decimal, child)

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
    true = depth <= @max_typed_depth and items + 1 <= 10_000 and bytes + extra <= @meta
    {items + 1, bytes + extra}
  end

  defp portable_budget(%{"type" => kind} = value, depth, state) do
    child = value["value"]
    extra = payload_bytes(kind, child, value)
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
             String.to_integer(child) in @i64_min..@i64_max,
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

  defp error_budget?(value) do
    {nodes, bytes} = portable_budget(value, 0, {0, 0})
    nodes <= 256 and bytes <= 16_384 and error_depth?(value, 0)
  rescue
    _ -> false
  end

  defp error_depth?(_, depth) when depth > 8, do: false

  defp error_depth?(%{"type" => "extension", "value" => value}, depth),
    do: error_depth?(value, depth + 1)

  defp error_depth?(%{"type" => "list", "value" => values}, depth),
    do: Enum.all?(values, &error_depth?(&1, depth + 1))

  defp error_depth?(%{"type" => "map", "value" => pairs}, depth),
    do: Enum.all?(pairs, fn [_, value] -> depth + 1 <= 8 and error_depth?(value, depth + 1) end)

  defp error_depth?(_, _), do: true

  defp error?(value) do
    fields?(value, ~w(code message details)) and text?(value["code"], 256, 1) and
      text?(value["message"], 4096, 0) and is_map(value["details"]) and
      value["details"]["type"] == "map" and typed?(value["details"], false, 0) and
      portable?(value["details"]) and error_budget?(value["details"])
  end

  defp root?(%{"type" => _} = value), do: typed?(value, true, 0)

  defp root?(
         %{
           "protocol" => @protocol,
           "method" => method,
           "call_id" => call,
           "delivery_seq" => sequence
         } = value
       )
       when method in @methods do
    identity?(call) and sequence?(sequence) and is_map(value["body"]) and
      case {value["kind"], value["status"]} do
        {"request", nil} ->
          fields?(value, ~w(protocol kind method call_id delivery_seq body))

        {"reply", status} when status in ["ok", "error"] ->
          fields?(value, ~w(protocol kind method call_id delivery_seq status body)) and
            (status == "ok" or
               (fields?(value["body"], ~w(fence dispatch error)) and
                  value["body"]["dispatch"] in ~w(not_dispatched possibly_dispatched) and
                  error?(value["body"]["error"])))

        _ ->
          false
      end
  end

  defp root?(_), do: false

  defp sequence?(sequence) when is_binary(sequence) and byte_size(sequence) in 1..20 do
    case Integer.parse(sequence) do
      {n, ""} when n >= 0 and n <= 18_446_744_073_709_551_615 -> Integer.to_string(n) == sequence
      _ -> false
    end
  end

  defp sequence?(_), do: false

  defp context(message, opts) do
    if message["method"] == "hello" and message["kind"] == "request" do
      true =
        Keyword.get(opts, :linked, false) or
          get_in(message, ["body", "session_grant", "mode"]) != "linked"
    end

    if request = opts[:request] do
      true = Enum.all?(~w(protocol method call_id delivery_seq), &(message[&1] == request[&1]))

      if request["method"] == "hello" and message["status"] == "ok" do
        sent = request["body"]
        received = message["body"]

        true =
          Enum.all?(
            ~w(client_id release_id deployment_sha256 codec_version access_profile session_principal),
            &(received[&1] == sent[&1])
          )

        true =
          Enum.all?(
            ~w(worker_id authority_id authority_epoch custody_ref),
            &(get_in(received, ["fence", &1]) == sent[&1])
          )
      end
    end

    :ok
  end
end
