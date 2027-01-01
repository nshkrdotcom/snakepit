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
    assert :ok = Value.validate_slots(%{"a" => handle, "b" => handle})
    assert :ok = Value.validate_slots(%{"data" => [%{"buffer" => handle}]})

    ext = %Value.Extension{namespace: "snakebridge", name: "variant", value: %{"ok" => handle}}
    assert :ok = Value.validate_slots(%{"wrapped" => ext})

    assert {:error, _} = Value.validate_slots(%{"too_many" => List.duplicate(handle, 65)})

    assert :ok =
             Value.validate_slots(%{
               "data" => %{bytes | data: binary_part(bytes.data, 0, 1_048_568)},
               "level" => 1
             })

    assert {:error, _} = Value.validate_slots(%{"data" => bytes, "level" => 1})
    list = List.duplicate(nil, 9_999)
    assert :ok = Value.validate_slots(%{"items" => list})
    assert {:error, _} = Value.validate_slots(%{"items" => list, "more" => nil})
    assert :ok = Value.validate_slots(%{"flags" => 18_446_744_073_709_551_615})
    assert {:error, _} = Value.validate_slots(%{"x" => [18_446_744_073_709_551_616]})
    assert {:error, _} = Value.validate_slots(%{"x" => [-9_223_372_036_854_775_809]})
    assert {:error, _} = Value.validate_slots(%{"bad key" => 1})
  end

  defmodule MultiSlotAdapter do
    @behaviour Snakepit.Core.Definition
    @impl true
    def lower(%{ref: ref}, slots, true),
      do:
        {:ok,
         %Operation{
           ref: ref,
           namespace: "rust",
           name: "merge",
           payload: %Operation.Slots{values: slots}
         }}

    def lower(_, _, _), do: {:error, Error.new(:invalid_arguments)}
    @impl true
    def validate_result(_, _), do: :ok
  end

  test "authority verifies every handle in multi-handle and nested slots and honors consumes capacity" do
    alias Snakepit.Core.{Authority, Catalog, Definition, Handle, Invocation, Scope}

    scope = %Scope{
      authority_id: "auth",
      authority_epoch: "11111111111111111111111111111111",
      domain_id: "worker",
      domain_epoch: "22222222222222222222222222222222",
      id: "33333333333333333333333333333333",
      owner_id: "owner",
      generation: 0,
      pool: nil
    }

    mk = fn id ->
      %Handle{
        authority_id: scope.authority_id,
        authority_epoch: scope.authority_epoch,
        domain_id: scope.domain_id,
        domain_epoch: scope.domain_epoch,
        scope_id: scope.id,
        scope_generation: scope.generation,
        owner_id: scope.owner_id,
        id: id,
        kind: "resource"
      }
    end

    h1 = mk.("44444444444444444444444444444444")
    h2 = mk.("55555555555555555555555555555555")
    stale = mk.("66666666666666666666666666666666")

    ref = %{
      "operation_id" => "op",
      "interface_hash" => "935f68319d4f227e02bfd54a0ddf85b8a242e42a4277aa5ef5eaab691710924e"
    }

    defn = %Definition{
      ref: ref,
      binding_id: "bind",
      adapter: MultiSlotAdapter,
      spec: %{},
      result: :handle,
      consumes: ["a"]
    }

    {:ok, catalog} = Catalog.new("cat", "dep", [defn])
    inventory = %{h1.id => h1, h2.id => h2}

    req = fn input ->
      %Request{
        request_id: "req",
        attempt_id: "att",
        budget_ms: 1_000,
        scope: scope,
        trace: %Trace{trace_id: "tr", span_id: "sp"},
        operation: %Invocation{ref: ref, input: input}
      }
    end

    assert {:ok, _} = Authority.prepare(catalog, req.(%{"a" => h1, "b" => h2}), inventory)

    ext = %Value.Extension{namespace: "sb", name: "rec", value: %{"items" => [h2]}}
    assert {:ok, _} = Authority.prepare(catalog, req.(%{"a" => h1, "nested" => ext}), inventory)

    # Stale second handle or nested handle must be rejected pre-dispatch.
    assert {:error, %{code: :stale_handle}} =
             Authority.prepare(catalog, req.(%{"a" => h1, "b" => stale}), inventory)

    bad_ext = %Value.Extension{namespace: "sb", name: "rec", value: %{"items" => [stale]}}

    assert {:error, %{code: :stale_handle}} =
             Authority.prepare(catalog, req.(%{"a" => h1, "nested" => bad_ext}), inventory)

    # At 32 live handles, consuming one slot frees capacity for a returned handle.
    full =
      for i <- 1..32, into: %{} do
        id = String.pad_leading(Integer.to_string(i, 16), 32, "0")
        h = mk.(id)
        {h.id, h}
      end

    live = Map.values(full) |> hd()
    assert {:ok, _} = Authority.prepare(catalog, req.(%{"a" => live}), full)

    for slots <- [
          %{"b" => live},
          %{"a" => 1},
          %{"a" => live, "b" => live},
          %{"a" => live, "b" => [live]}
        ] do
      assert {:error, %{code: :invalid_arguments}} = Authority.prepare(catalog, req.(slots), full)
    end

    {:ok, mut} = Catalog.new("cat", "dep", [%{defn | consumes: [], mutates: ["a"]}])

    assert {:error, %{code: :invalid_arguments}} =
             Authority.prepare(mut, req.(%{"a" => live, "b" => live}), full)

    request = req.(%{"a" => live})

    for {code, safety} <- [
          {"cleanup_unresolved", :quarantine},
          {:invalid_foreign_result, :quarantine},
          {"foreign_error", :unassessed}
        ] do
      failed = Outcome.failed(request, Error.new(code))

      assert %{status: :completed, resource_safety: ^safety} =
               receipt =
               Authority.assess(request, defn, failed)

      assert Outcome.valid_for?(receipt, request)
    end

    assert %{status: :unknown, resource_safety: :quarantine} =
             Authority.assess(request, defn, Outcome.unknown(request, :deadline))

    non_consuming = %{defn | consumes: []}
    {:ok, catalog2} = Catalog.new("cat", "dep", [non_consuming])

    assert {:error, %{code: :handle_capacity}} =
             Authority.prepare(catalog2, req.(%{"a" => live}), full)
  end
end
