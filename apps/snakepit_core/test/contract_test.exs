defmodule Snakepit.Core.ContractTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Attempt, Error, Operation, Outcome, Request, Target, Trace, Value}

  defp request do
    %Request{
      request_id: "request-a",
      attempt_id: "attempt-a",
      budget_ms: 500,
      operation: %Operation{namespace: "example", name: "echo", payload: [1, nil]},
      trace: %Trace{trace_id: "trace-a", span_id: "span-a"}
    }
  end

  test "deadline before dispatch is rejected but after possible dispatch is unknown" do
    request = request()
    {before, _} = Attempt.step(Attempt.new(request), :deadline)
    assert before.outcome.status == :rejected
    {sent, [:dispatch]} = Attempt.step(Attempt.new(request), :dispatch)
    {after_send, _} = Attempt.step(sent, :deadline)
    assert after_send.outcome.status == :unknown
    assert after_send.outcome.trace == request.trace
    assert after_send.outcome.attempt_id == request.attempt_id
  end

  test "late completion never overwrites returned uncertainty" do
    request = request()
    {sent, _} = Attempt.step(Attempt.new(request), :dispatch)
    {expired, _} = Attempt.step(sent, :deadline)
    assert {^expired, []} = Attempt.step(expired, {:reply, Outcome.completed(request, 42)})
  end

  test "a reply cannot complete an attempt before its dispatch boundary" do
    request = request()
    pending = Attempt.new(request)
    assert {^pending, []} = Attempt.step(pending, {:reply, Outcome.completed(request, 42)})
  end

  test "mismatched completion cannot settle this attempt" do
    request = request()
    {sent, _} = Attempt.step(Attempt.new(request), :dispatch)
    reply = Outcome.completed(%{request | attempt_id: "stale-attempt"}, 42)
    {settled, _} = Attempt.step(sent, {:reply, reply})
    assert settled.outcome.status == :unknown
    assert settled.outcome.error.code == :invalid_reply
  end

  test "known nondispatch evidence stays distinct from unknown transport failure" do
    {sent, _} = Attempt.step(Attempt.new(request()), :dispatch)
    {settled, _} = Attempt.step(sent, {:not_dispatched, Error.new(:unavailable)})
    assert settled.outcome.status == :rejected
  end

  test "target carries optional authority placement without a local server address" do
    target = %Target{authority_id: "host", selector: {:worker, "one"}}
    assert target.node == :local
    assert :ok = Target.validate(target)
    assert :ok = Target.validate(%{target | node: "future-authority-placement"})
    assert {:error, _} = Target.validate(%{target | node: :arbitrary_node})
    assert {:error, _} = Target.validate(%{target | selector: self()})
  end

  test "request contains portable durations and validates every nested value" do
    assert :ok = Request.validate(request())
    assert {:error, _} = Request.validate(%{request() | budget_ms: 0})
    bad = %{request() | operation: %Operation{namespace: "x", name: "x", payload: self()}}
    assert {:error, _} = Request.validate(bad)
  end

  test "tagged values preserve integers, bytes and user data with protocol-looking keys" do
    value = %{
      "type" => "handle",
      "big" => Integer.pow(10, 80),
      "blob" => %Value.Bytes{data: <<0, 255, 13>>},
      "tuple" => %Value.Extension{namespace: "python", name: "tuple", value: [nil, true]}
    }

    assert {:ok, wire} = Value.encode(value)
    assert {:ok, ^value} = Value.decode(wire)
    assert wire["type"] == "map"
  end

  test "wire duplicate keys and unsupported tags are rejected without atom creation" do
    assert {:error, _} =
             Value.decode(%{
               "type" => "map",
               "value" => [
                 ["same", %{"type" => "null"}],
                 ["same", %{"type" => "null"}]
               ]
             })

    assert {:error, _} = Value.decode(%{"type" => "an-unregistered-type", "value" => 4})
  end

  test "depth, node and byte limits are checked before admission" do
    assert {:error, _} = Value.validate([[[1]]], max_depth: 2)
    assert {:error, _} = Value.validate([1, 2, 3], max_items: 3)
    assert {:error, _} = Value.validate("four", max_bytes: 3)
  end

  test "outcome worker metadata cannot carry a local process or extra host state" do
    outcome = Outcome.completed(request(), nil)

    assert :ok =
             Outcome.validate(%{
               outcome
               | worker: %{worker_id: "worker", incarnation_id: "guest"}
             })

    assert {:error, _} = Outcome.validate(%{outcome | worker: self()})

    assert {:error, _} =
             Outcome.validate(%{
               outcome
               | worker: %{worker_id: "worker", incarnation_id: "guest", pid: self()}
             })
  end
end
