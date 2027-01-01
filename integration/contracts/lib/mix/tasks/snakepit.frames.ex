defmodule Mix.Tasks.Snakepit.Frames do
  @shortdoc "Generate or check the independent PG3 fixtures"
  @moduledoc """
  Run mix snakepit.frames from integration/contracts to regenerate both the
  workspace corpus and its Python source-distribution copy. Use --check for
  read-only verification. This encoder deliberately imports no SDK.
  """
  use Mix.Task

  @root Path.expand("../../../../..", __DIR__)
  @outputs ~w(contracts/frame-vectors.json python/contracts/frame-vectors.json)

  @impl true
  def run([]) do
    bytes = corpus()
    for file <- @outputs, do: File.write!(Path.join(@root, file), bytes)
    :ok
  end

  def run(["--check"]) do
    bytes = corpus()

    for file <- @outputs do
      if File.read!(Path.join(@root, file)) != bytes, do: Mix.raise("Stale PG3 fixture #{file}")
    end

    :ok
  end

  defp corpus do
    source = File.read!(Path.join(@root, "contracts/frame-source.json"))
    # Preserve the author's object order in the JSON. PG3 sorts generic map
    # keys but keeps the supplied order of typed entries, even in bad frames.
    finish = fn pairs, acc -> {{:object, Enum.reverse(pairs)}, acc} end
    {{:object, fields}, _, ""} = :json.decode(source, nil, %{object_finish: finish})
    {"vectors", cases} = List.keyfind(fields, "vectors", 0)
    result = List.keyreplace(fields, "vectors", 0, {"vectors", Enum.map(cases, &vector/1)})
    :json.format({:object, result}, &format/3, %{max: 0}) |> IO.iodata_to_binary()
  end

  defp format({:object, fields}, encode, state),
    do: :json.format_key_value_list(fields, encode, state)

  defp format(value, encode, state), do: :json.format_value(value, encode, state)

  defp vector({:object, fields}) do
    case List.keytake(fields, "message", 0) do
      nil ->
        {{"raw_hex", hex}, rest} = List.keytake(fields, "raw_hex", 0)
        {:object, rest ++ [{"frame_hex", hex}]}

      {{"message", {:object, pairs} = message}, rest} ->
        hex =
          bytes(["PG3\0", encode(message)])
          |> IO.iodata_to_binary()
          |> Base.encode16(case: :lower)

        metadata =
          case Map.new(pairs) do
            %{"method" => "hello", "kind" => "request"} -> [{"metadata", message}]
            _ -> []
          end

        {:object, rest ++ [{"frame_hex", hex} | metadata]}
    end
  end

  defp bytes(data), do: [<<IO.iodata_length(data)::32>>, data]
  defp sequence(tag, values, encode), do: [<<tag, length(values)::32>>, Enum.map(values, encode)]
  defp hex(data), do: Base.decode16!(data, case: :mixed)

  defp integer(n, tag) when n in -9_223_372_036_854_775_808..9_223_372_036_854_775_807,
    do: <<tag, n::signed-64>>

  defp integer(n, tag) when n in 9_223_372_036_854_775_808..18_446_744_073_709_551_615,
    do: <<tag + 1, n::64>>

  defp integer(n, 0x13), do: [0x15, bytes(Integer.to_string(n))]

  defp encode(:null), do: 0
  defp encode(false), do: 1
  defp encode(true), do: 2
  defp encode(n) when is_integer(n), do: integer(n, 3)
  defp encode(n) when is_float(n), do: <<5, n::float>>
  defp encode(s) when is_binary(s), do: [6, bytes(s)]
  defp encode(list) when is_list(list), do: sequence(7, list, &encode/1)

  defp encode({:object, pairs}) do
    case Map.new(pairs) do
      %{"type" => _} = value -> typed(value)
      _ -> sequence(8, Enum.sort(pairs), fn {k, v} -> [bytes(k), encode(v)] end)
    end
  end

  defp typed(%{"type" => "null"}), do: 0x10

  defp typed(%{"type" => "boolean", "value" => b}) when is_boolean(b),
    do: if(b, do: 0x12, else: 0x11)

  defp typed(%{"type" => "integer", "value" => n}), do: integer(String.to_integer(n), 0x13)
  defp typed(%{"type" => "float", "value" => f}), do: <<0x16, f::float>>
  defp typed(%{"type" => "string", "value" => s}), do: [0x17, bytes(s)]
  defp typed(%{"type" => "bytes", "value" => {:object, [{"hex", s}]}}), do: [0x18, bytes(hex(s))]
  defp typed(%{"type" => "list", "value" => items}), do: sequence(0x19, items, &encode/1)

  defp typed(%{"type" => t, "value" => entries}) when t in ["map", "slots"] do
    tag = if t == "map", do: 0x1A, else: 0x1D
    sequence(tag, entries, fn [k, v] -> [bytes(k), encode(v)] end)
  end

  defp typed(%{"type" => "extension", "namespace" => ns, "name" => name, "value" => v}),
    do: [0x1C, bytes(ns), bytes(name), encode(v)]

  defp typed(%{"type" => "handle", "value" => {:object, fields}}) do
    h = Map.new(fields)

    [
      0x1B,
      bytes(h["authority_id"]),
      hex(h["authority_epoch"]),
      bytes(h["domain_id"]),
      hex(h["domain_epoch"]),
      hex(h["scope_id"]),
      <<Map.fetch!(h, "scope_generation")::32>>,
      bytes(h["owner_id"]),
      hex(h["id"]),
      bytes(h["kind"])
    ]
  end
end
