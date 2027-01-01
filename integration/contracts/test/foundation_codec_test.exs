defmodule Foundation.CodecTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Frame, Value}

  test "guest trace keeps the core shape and narrows its transport fields" do
    trace = fn schema ->
      path = Path.expand("../../../contracts/pit-#{schema}.schema.json", __DIR__)
      JSON.decode!(File.read!(path))["$defs"]["Trace"] |> Map.delete("description")
    end

    assert trace.("guest") ==
             update_in(
               trace.("core"),
               ["properties"],
               &Map.merge(&1, %{
                 "trace_flags" => %{"const" => "00"},
                 "tracestate" => %{"type" => "null"},
                 "metadata" => %{"$ref" => "pit-core.schema.json#/$defs/MapValue"}
               })
             )
  end

  test "all authoritative vectors run through the production Frame parser" do
    assert :ok = Mix.Tasks.Snakepit.Frames.run(["--check"])

    corpus =
      File.read!(Path.expand("../../../contracts/frame-vectors.json", __DIR__)) |> JSON.decode!()

    requests = Map.new(corpus["vectors"], &{&1["name"], &1["metadata"]})

    for vector <- corpus["vectors"] do
      bytes = Base.decode16!(vector["frame_hex"], case: :lower)
      context = vector["context"] || %{}

      options = [
        linked: Map.get(context, "qualified_linked_custody", true),
        request: requests[context["matching_request"]]
      ]

      case {vector["expected"], Frame.decode(bytes, options)} do
        {"accept", {:ok, value}} -> assert Frame.encode(value) == bytes
        {state, :error} when state in ["reject", "reject_context"] -> :ok
        actual -> flunk("#{vector["name"]}: #{inspect(actual)}")
      end
    end

    assert length(corpus["vectors"]) >= 65
  end

  test "neutral bigint and cumulative node/byte boundaries remain distinct" do
    wide = Integer.pow(2, 256)
    assert {:ok, encoded} = Value.encode(wide)
    assert {:ok, ^wide} = Value.decode(encoded)
    assert {:ok, ^encoded} = Frame.decode(Frame.encode(encoded))
    assert {:error, _} = Value.validate(for(_ <- 1..101, do: List.duplicate(nil, 100)))
    assert {:error, _} = Value.validate(List.duplicate(String.duplicate("x", 16_384), 66))
    invalid_count = <<9::32, "PG3", 0, 7, 4_294_967_295::32>>
    assert :error = Frame.decode(invalid_count)
  end

  test "coalesced frames retain complete boundaries and finite drain budget" do
    message = %{"type" => "string", "value" => String.duplicate("x", 90)}
    frame = Frame.encode(message)
    <<prefix::binary-size(97), tail::binary>> = frame

    assert {:ok, [^message, ^message], ""} =
             Frame.feed(prefix, tail <> frame, limits: %{"frame_bytes" => 128})

    tiny = Frame.encode(%{"type" => "null"})
    assert {:ok, first, remaining} = Frame.feed("", :binary.copy(tiny, 40))
    assert length(first) == 32
    assert {:ok, final, ""} = Frame.feed(remaining, "")
    assert length(final) == 8
  end
end
