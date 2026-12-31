defmodule Snakepit.GRPC.CodecTest do
  use ExUnit.Case, async: true
  alias Snakepit.Channel.Frame
  alias Snakepit.Core.{Operation, Outcome, Request, Trace, Value}
  alias Snakepit.GRPC.Codec

  defp request do
    %Request{
      request_id: "request",
      attempt_id: "attempt",
      budget_ms: 1000,
      operation: %Operation{namespace: "test", name: "echo", payload: %{"type" => "handle"}},
      trace: %Trace{
        trace_id: "trace",
        span_id: "span",
        metadata: Map.new(1..64, &{to_string(&1), &1})
      }
    }
  end

  test "frame includes the complete protobuf message and five-byte gRPC prefix" do
    assert {:ok, frame} = Codec.frame(%{})
    assert frame.body == "{}"
    assert Codec.frame_size(byte_size(frame.body)) == 11
    assert byte_size(Frame.encode(frame)) + 5 == 11
    assert {:ok, %{}} = Codec.unframe(frame, 11)
    assert {:error, _} = Codec.unframe(frame, 10)
    assert {:error, _} = Codec.frame(%{}, 10)
  end

  test "JSON depth and duplicate control keys are rejected" do
    assert {:error, _} = Codec.unframe(%Frame{protocol: 1, body: String.duplicate("[", 129)})
    assert {:error, _} = Codec.unframe(%Frame{protocol: 1, body: ~s({"x":1,"x":2})})
    assert {:error, _} = Codec.unframe(%Frame{protocol: 2, body: "{}"})
    assert {:ok, frame} = Codec.frame(%{"quoted" => ~s([\"\\])})
    assert {:ok, %{"quoted" => ~s([\"\\])}} = Codec.unframe(frame)
  end

  test "request payload maps remain tagged data and trace is preserved" do
    assert {:ok, encoded} = Codec.request(request())
    assert encoded["operation"]["payload"]["type"] == "map"
    assert encoded["trace"]["metadata"]["type"] == "map"
    assert encoded["budget_ms"] == 1000
    refute Map.has_key?(encoded, "caller")
  end

  test "outcome must match request, trace and authenticated peer fences" do
    req = request()
    peer = %{worker_id: "worker", incarnation_id: "incarnation"}
    assert {:ok, request_wire} = Codec.request(req)
    assert {:ok, value} = Value.encode(%Value.Bytes{data: <<0, 255>>})

    outcome = %{
      "status" => "completed",
      "request_id" => req.request_id,
      "attempt_id" => req.attempt_id,
      "trace" => request_wire["trace"],
      "value" => value,
      "error" => nil,
      "worker" => %{"worker_id" => "worker", "incarnation_id" => "incarnation"}
    }

    assert {:ok, %Outcome{value: %Value.Bytes{data: <<0, 255>>}}} =
             Codec.outcome(outcome, req, peer)

    assert {:error, _} = Codec.outcome(Map.put(outcome, "attempt_id", "other"), req, peer)
    assert {:error, _} = Codec.outcome(outcome, req, %{peer | incarnation_id: "replacement"})
    bad_trace = put_in(outcome, ["trace", "span_id"], "other")
    assert {:error, _} = Codec.outcome(bad_trace, req, peer)
  end
end
