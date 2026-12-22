defmodule Snakepit.Core.PG2Test do
  use ExUnit.Case, async: true
  alias Snakepit.Core.PG2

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

      case {v["expected"], PG2.decode(data, opts)} do
        {"accept", {:ok, msg}} ->
          assert {:ok, ^msg} = PG2.decode(PG2.encode(msg), opts)

        {expected, :error} when expected in ["reject", "reject_context"] ->
          :ok

        _ ->
          flunk(v["name"])
      end
    end
  end

  test "fragmented prefix, raw tail and coalesced frames" do
    msg = %{"type" => "bytes", "value" => <<0, 255>>}
    frame = PG2.encode(msg)
    <<head::binary-size(3), rest::binary>> = frame
    assert {:ok, [], ^head} = PG2.feed("", head)
    assert {:ok, [^msg, ^msg], ""} = PG2.feed(head, rest <> frame)
  end
end
