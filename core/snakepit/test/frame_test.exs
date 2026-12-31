defmodule Snakepit.Core.FrameTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.Frame

  test "common wire corpus and contextual Hello evidence" do
    cases =
      File.read!(Path.expand("../../../contracts/frame-vectors.json", __DIR__))
      |> JSON.decode!()
      |> Map.fetch!("vectors")

    messages = Map.new(cases, &{&1["name"], &1["metadata"]})

    for v <- cases do
      data = Base.decode16!(v["frame_hex"], case: :mixed)
      context = v["context"] || %{}

      opts = [
        linked: Map.get(context, "qualified_linked_custody", true),
        request: messages[context["matching_request"]]
      ]

      case {v["expected"], Frame.decode(data, opts)} do
        {"accept", {:ok, msg}} ->
          assert {:ok, ^msg} = Frame.decode(Frame.encode(msg), opts)

        {expected, :error} when expected in ["reject", "reject_context"] ->
          :ok

        _ ->
          flunk(v["name"])
      end
    end
  end

  test "fragmented prefix, raw tail and coalesced frames" do
    msg = %{"type" => "bytes", "value" => <<0, 255>>}
    frame = Frame.encode(msg)
    <<head::binary-size(3), rest::binary>> = frame
    assert {:ok, [], ^head} = Frame.feed("", head)
    assert {:ok, [^msg, ^msg], ""} = Frame.feed(head, rest <> frame)
  end

  test "error details charge aggregate nodes and raw bytes" do
    failure = fn details ->
      %{
        "protocol" => 2,
        "kind" => "reply",
        "method" => "invoke",
        "call_id" => String.duplicate("1", 32),
        "status" => "unknown",
        "error" => %{"code" => "test", "message" => "", "details" => details}
      }
    end

    nodes = %{
      "type" => "map",
      "value" => for(n <- 1..5000, do: [Integer.to_string(n), %{"type" => "null"}])
    }

    assert_raise MatchError, fn -> Frame.encode(failure.(nodes)) end

    bytes = %{
      "type" => "map",
      "value" =>
        for(k <- ["a", "b"], do: [k, %{"type" => "bytes", "value" => :binary.copy("x", 524_288)}])
    }

    assert_raise MatchError, fn -> Frame.encode(failure.(bytes)) end

    boundary = %{
      "type" => "map",
      "value" => [["k", %{"type" => "bytes", "value" => :binary.copy("x", 1_048_575)}]]
    }

    expected = failure.(boundary)
    assert {:ok, ^expected} = Frame.decode(Frame.encode(expected))
  end

  test "maximum physical frame includes its length prefix" do
    build = fn build, last ->
      lengths = List.duplicate(1_048_576, 7) ++ [last]

      {values, raw_size} =
        Enum.map_reduce(lengths, 0, fn length, offset ->
          {%{"type" => "bytes", "value" => %{"offset" => offset, "length" => length}},
           offset + length}
        end)

      metadata = JSON.encode!(%{"type" => "list", "value" => values})
      adjusted = 8_388_608 - 4 - byte_size(metadata) - 7 * 1_048_576

      if adjusted == last do
        <<8_388_608::32, byte_size(metadata)::32, metadata::binary, 0::size(raw_size * 8)>>
      else
        build.(build, adjusted)
      end
    end

    frame = build.(build, 1_047_552)
    assert byte_size(frame) == 8_388_612
    assert {:ok, message} = Frame.decode(frame)
    assert byte_size(Frame.encode(message)) == byte_size(frame)
    assert :error = Frame.decode(binary_part(frame, 0, byte_size(frame) - 1))
    <<_::32, rest::binary>> = frame
    assert :error = Frame.decode(<<8_388_609::32, rest::binary, 0>>)
  end

  test "bare integer tokens are bounded before conversion" do
    json =
      ~s({"protocol":2,"kind":"request","method":"invoke","call_id":"#{String.duplicate("1", 32)}","body":{"n":#{String.duplicate("9", 100_000)}}})

    frame = <<byte_size(json) + 4::32, byte_size(json)::32, json::binary>>
    assert :error = Frame.decode(frame)
  end

  test "adversarial 7 MiB JSON inputs abort before materialization" do
    framed = fn json -> <<byte_size(json) + 4::32, byte_size(json)::32, json::binary>> end

    # 1. Dense 7 MiB array (~3.5M integer elements)
    dense_arr = "[" <> String.duplicate("0,", 3_500_000) <> "0]"
    assert byte_size(dense_arr) <= 7 * 1_048_576
    assert :error = Frame.decode(framed.(dense_arr))

    # 2. Excessive nesting beyond 112
    deep = String.duplicate("[", 200) <> "0" <> String.duplicate("]", 200)
    assert :error = Frame.decode(framed.(deep))

    # 3. Duplicate key rejected before insertion
    dup = ~s({"type":"null","type":"null"})
    assert :error = Frame.decode(framed.(dup))

    # 4. Giant 2.5 MiB string rejected during decode
    giant = ~s({"type":"string","value":"#{String.duplicate("a", 2_500_000)}"})
    assert :error = Frame.decode(framed.(giant))

    # 5. Late invalid trailing byte inside oversized array still rejected cleanly
    late_bad = "[" <> String.duplicate("0,", 200_000) <> "bad]"
    assert :error = Frame.decode(framed.(late_bad))
  end
end
