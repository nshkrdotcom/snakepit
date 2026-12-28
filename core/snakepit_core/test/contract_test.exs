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
    assert Value.decode(%{
             "type" => "map",
             "value" => [
               ["same", %{"type" => "null"}],
               ["same", %{"type" => "null"}]
             ]
           }) == {:error, Error.new(:invalid_value, "Duplicate or invalid map key")}

    assert Value.decode(%{"type" => "an-unregistered-type", "value" => 4}) ==
             {:error, Error.new(:invalid_value, "Unknown or malformed wire value")}
  end

  test "depth, node and byte limits are checked before admission" do
    value = %{
      "x" => %Value.Extension{
        namespace: "n",
        name: "e",
        value: [-12, %Value.Bytes{data: <<255>>}]
      }
    }

    wire = %{
      "type" => "map",
      "value" => [
        [
          "x",
          %{
            "type" => "extension",
            "namespace" => "n",
            "name" => "e",
            "value" => %{
              "type" => "list",
              "value" => [
                %{"type" => "integer", "value" => "-12"},
                %{"type" => "bytes", "value" => "/w=="}
              ]
            }
          }
        ]
      ]
    }

    # Map, key, extension, list and its two leaves; three name bytes, eight for -12 and one opaque byte.
    exact = [max_depth: 3, max_items: 6, max_bytes: 12]
    assert {:ok, ^value} = Value.decode(wire)

    for limits <- [exact, [max_depth: 4, max_items: 7, max_bytes: 13]] do
      assert :ok = Value.validate(value, limits)
      assert {:ok, ^value} = Value.decode(wire, limits)
    end

    for {limit, message} <- [
          max_depth: "Value exceeds nesting depth",
          max_items: "Value exceeds node count",
          max_bytes: "Value exceeds byte budget"
        ] do
      limits = Keyword.update!(exact, limit, &(&1 - 1))
      expected = {:error, Error.new(:invalid_value, message)}
      assert Value.validate(value, limits) == expected
      assert Value.decode(wire, limits) == expected
    end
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

  test "invocation names are control and roots share the full copy allowance" do
    alias Snakepit.Core.Value
    bytes = %Value.Bytes{data: :binary.copy("x", 1_048_576)}

    handle = %Snakepit.Core.Handle{
      authority_id: "a",
      authority_epoch: "e",
      domain_id: "d",
      domain_epoch: "e",
      scope_id: "s",
      scope_generation: 0,
      owner_id: "o",
      id: "h",
      kind: "buffer"
    }

    assert :ok = Value.validate_slots(%{"data" => bytes, "buffer" => handle})
    assert {:error, _} = Value.validate_slots(%{"a" => handle, "b" => handle})
    assert {:error, _} = Value.validate_slots(%{"data" => [%{"buffer" => handle}]})

    assert :ok =
             Value.validate_slots(%{
               "data" => %{bytes | data: binary_part(bytes.data, 0, 1_048_568)},
               "level" => 1
             })

    assert {:error, _} = Value.validate_slots(%{"data" => bytes, "level" => 1})
    list = List.duplicate(nil, 9_999)
    assert :ok = Value.validate_slots(%{"items" => list})
    assert {:error, _} = Value.validate_slots(%{"items" => list, "more" => nil})
    assert {:error, _} = Value.validate_slots(%{"x" => [9_223_372_036_854_775_808]})
    assert {:error, _} = Value.validate_slots(%{"bad key" => 1})
  end
end
