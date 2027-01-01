defmodule Snakepit.Core.FrameTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.Frame

  test "session reads admit the outer prefix before the Hello or selected body" do
    assert {:ok, 4} = Frame.read_size("", nil)
    assert {:ok, 1} = Frame.read_size(<<0, 0, 128>>, nil)
    assert {:ok, 32_768} = Frame.read_size(<<32_768::32>>, nil)
    assert :error = Frame.read_size(<<32_769::32>>, nil)
    assert :error = Frame.feed("", <<32_769::32>>, limits: Frame.session_limits(nil))
    selected = %{"frame_bytes" => 256}
    assert {:ok, 251} = Frame.read_size(<<256::32, "PG3", 0, 0>>, selected)
    assert :error = Frame.read_size(<<257::32>>, selected)
    assert :error = Frame.feed("", <<257::32>>, limits: Frame.session_limits(selected))
    assert {:ok, 131_072} = Frame.read_size(<<8_388_608::32>>, %{"frame_bytes" => 8_388_608})
  end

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
          reencoded = Frame.encode(msg)
          assert reencoded == data, "canonical roundtrip failed for #{v["name"]}"
          assert {:ok, ^msg} = Frame.decode(reencoded, opts)

        {expected, :error} when expected in ["reject", "reject_context"] ->
          :ok

        other ->
          flunk("#{v["name"]}: expected #{v["expected"]}, got #{inspect(other)}")
      end
    end
  end

  test "fragmented prefix, raw bytes and coalesced frames" do
    msg = %{"type" => "bytes", "value" => <<0, 255>>}
    frame = Frame.encode(msg)
    <<head::binary-size(3), rest::binary>> = frame
    assert {:ok, [], ^head} = Frame.feed("", head)
    assert {:ok, [^msg, ^msg], ""} = Frame.feed(head, rest <> frame)
  end

  test "mixed PG2 JSON peer is rejected immediately before full frame arrival" do
    pg2_json = ~s({"type":"null"})
    pg2_frame = <<byte_size(pg2_json) + 4::32, byte_size(pg2_json)::32, pg2_json::binary>>
    assert :error = Frame.decode(pg2_frame)
    # Even just the 8-byte header (size + json_len instead of PG3\0) fails closed in feed/3
    assert :error = Frame.feed("", binary_part(pg2_frame, 0, 8))
  end

  test "error details charge aggregate nodes and raw bytes" do
    failure = fn details ->
      %{
        "protocol" => 4,
        "kind" => "reply",
        "method" => "invoke",
        "call_id" => String.duplicate("1", 32),
        "delivery_seq" => "1",
        "status" => "error",
        "body" => %{
          "fence" => Snakepit.Test.GuestFixture.fence(),
          "dispatch" => "not_dispatched",
          "error" => %{"code" => "test", "message" => "", "details" => details}
        }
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
      "value" => [["k", %{"type" => "bytes", "value" => :binary.copy("x", 16_383)}]]
    }

    expected = failure.(boundary)
    assert {:ok, ^expected} = Frame.decode(Frame.encode(expected))
  end

  test "maximum physical frame includes its length prefix" do
    # 4 (magic) + 1 (V_LIST) + 4 (count=8) + 8 * 5 (V_BYTES headers) = 49 bytes overhead
    last = 8_388_608 - 49 - 7 * 1_048_576
    lengths = List.duplicate(1_048_576, 7) ++ [last]

    message = %{
      "type" => "list",
      "value" => Enum.map(lengths, &%{"type" => "bytes", "value" => :binary.copy(<<0>>, &1)})
    }

    frame = Frame.encode(message)
    assert byte_size(frame) == 8_388_612
    assert {:ok, ^message} = Frame.decode(frame)
    assert :error = Frame.decode(binary_part(frame, 0, byte_size(frame) - 1))
    <<_::32, rest::binary>> = frame
    assert :error = Frame.decode(<<8_388_609::32, rest::binary, 0>>)
  end

  test "adversarial PG3 frames abort before allocation" do
    framed = fn body -> <<byte_size(body) + 4::32, "PG3", 0, body::binary>> end

    # 1. Oversized list count (u32 max) in tiny frame
    assert :error = Frame.decode(framed.(<<0x07, 0xFF, 0xFF, 0xFF, 0xFF>>))
    assert :error = Frame.decode(framed.(<<0x19, 0xFF, 0xFF, 0xFF, 0xFF>>))

    # 2. Dense 7 MiB list claiming 7,000,000 elements (> MAX_NODES=131,072) rejected immediately
    dense_payload = <<0x07, 7_000_000::32>> <> :binary.copy(<<0x00>>, 7_000_000)
    assert :error = Frame.decode(framed.(dense_payload))

    # 3. Excessive nesting beyond 112
    deep = :binary.copy(<<0x07, 1::32>>, 150) <> <<0x00>>
    assert :error = Frame.decode(framed.(deep))

    # 4. Duplicate / unsorted object keys rejected before insertion
    dup_obj = <<0x08, 2::32, 1::32, "a", 0x00, 1::32, "a", 0x00>>
    assert :error = Frame.decode(framed.(dup_obj))
    unsorted_obj = <<0x08, 2::32, 1::32, "b", 0x00, 1::32, "a", 0x00>>
    assert :error = Frame.decode(framed.(unsorted_obj))

    # 5. Giant 2.5 MiB string rejected immediately on length prefix
    giant = <<0x17, 2_500_000::32>> <> :binary.copy("a", 2_500_000)
    assert :error = Frame.decode(framed.(giant))

    # 6. Non-finite floats (+Inf, NaN)
    assert :error =
             Frame.decode(framed.(<<0x16, 0x7F, 0xF0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00>>))

    assert :error =
             Frame.decode(framed.(<<0x16, 0x7F, 0xF8, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00>>))

    # 7. Invalid UTF-8
    assert :error = Frame.decode(framed.(<<0x17, 2::32, 0xFF, 0xFE>>))

    # 8. Non-canonical u64 (< 2^63) and non-canonical bigint (fits in i64)
    assert :error = Frame.decode(framed.(<<0x14, 42::unsigned-big-64>>))
    assert :error = Frame.decode(framed.(<<0x15, 2::32, "42">>))
  end
end
