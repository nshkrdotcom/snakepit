defmodule Contract.DirectTest do
  use ExUnit.Case, async: true
  defmodule LocalResource do
    defstruct [:domain, :epoch, :type_id, :token, :owner_lane, :release]
  end
  use ExUnitProperties
  import Contract.Client
  alias Snakepit.Core.{Outcome, Requirements, Value}

  setup do
    book = start_supervised!({Agent, fn -> [] end})
    runs = start_supervised!({Agent, fn -> 0 end}, id: :property_runs)
    %{book: book, runs: runs, a: start("a", book), b: start("b", book)}
  end

  @tag foundation_witness: "Q10.property.P1", foundation_property: %{family: "Pit.P1", max_runs: 100, history_min: 1, history_max: 20}
  property "P1 histories preserve routing, values, certainty and correlation", ctx do
    leaf =
      one_of([
        integer(-9_223_372_036_854_775_808..9_223_372_036_854_775_807),
        string(:utf8, max_length: 32),
        boolean(),
        constant(nil),
        map(binary(max_length: 64), &%Value.Bytes{data: &1})
      ])

    value =
      one_of([
        leaf,
        list_of(leaf, max_length: 5),
        fixed_map(%{"type" => constant("handle"), "value" => list_of(leaf, max_length: 3)})
      ])

    command = tuple({member_of(["a", "b"]), member_of(["echo", "fail", "deny"]), value})

    check all(commands <- list_of(command, min_length: 1, max_length: 20), max_runs: 100) do
      # A fresh journal for every replay and shrink. Keep both clients warm.
      Agent.update(ctx.book, fn _ -> [] end)

      expected =
        for {id, name, data} <- commands, reduce: [] do
          history ->
            req = request(name, data)

            req =
              if name == "deny",
                do: %{req | requirements: %Requirements{approved_fences: []}},
                else: req

            call = if id == "a", do: ctx.a, else: ctx.b
            result = call.(req)

            assert {result.request_id, result.attempt_id, result.trace} ==
                     {req.request_id, req.attempt_id, req.trace}

            case name do
              "echo" ->
                assert %Outcome{status: :completed, error: nil, value: ^data} = result

              "fail" ->
                assert %Outcome{status: :completed, error: %{code: :domain_error}} = result

              "deny" ->
                assert %Outcome{status: :rejected} = result
            end

            if name == "deny", do: history, else: [{id, req.attempt_id, data} | history]
        end

      assert history(ctx.book) == Enum.reverse(expected)
      Agent.update(ctx.runs, &(&1 + 1))
    end
    assert Agent.get(ctx.runs, & &1) == 100
  end

  @tag foundation_witness: "Q10.property.P2", foundation_property: %{family: "Pit.P2", max_runs: 20, contenders_min: 1, contenders_max: 4}
  property "P2 either worker may stall without serializing its sibling", ctx do
    check all(
            {first, count, value} <- tuple({boolean(), integer(1..4), integer(-100..100)}),
            max_runs: 20
          ) do
      Agent.update(ctx.book, fn _ -> [] end)
      {a, b, left, right} = if first, do: {ctx.a, ctx.b, "a", "b"}, else: {ctx.b, ctx.a, "b", "a"}
      req = request("park", value)
      parked = Task.async(fn -> a.(req) end)
      attempt = req.attempt_id
      assert_receive {:committed, ^attempt, barrier}
      contenders = for n <- 1..count, do: Task.async(fn -> a.(request("echo", n)) end)
      other = request("echo", value)
      assert %{status: :completed, value: ^value} = b.(other)

      for task <- contenders do
        assert %{status: :rejected, error: %{code: :busy}} = Task.await(task)
      end

      send(barrier, :reply)
      assert %{status: :completed, attempt_id: ^attempt, value: ^value} = Task.await(parked)
      assert history(ctx.book) == [{left, attempt, value}, {right, other.attempt_id, value}]
      Agent.update(ctx.runs, &(&1 + 1))
    end
    assert Agent.get(ctx.runs, & &1) == 20
  end

  @tag foundation_witness: "Q10.property.stale_context"
  test "P2 a stale context cannot follow a reused name", %{a: old, book: book} do
    stop_supervised!({:host, "a"})
    fresh = start("a", book)
    assert %{status: :rejected} = old.(request("echo", "old"))
    assert %{status: :completed} = fresh.(request("echo", "fresh"))
    assert [{"a", _, "fresh"}] = history(book)
  end

  test "P3 refuse invalid budgets, capabilities and oversized data before effects", ctx do
    for req <- [
          request("echo", nil, 0),
          request("echo", String.duplicate("x", 1_048_577)),
          %{
            request("echo", nil)
            | requirements: %Requirements{capabilities: %{"missing" => true}}
          }
        ] do
      assert %{status: :rejected} = ctx.a.(req)
    end

    assert history(ctx.book) == []
  end

  test "P3 local resources cannot escape inside an ordinary copied argument", ctx do
    local = %LocalResource{
      domain: "a",
      epoch: 1,
      type_id: "frame",
      token: 42,
      owner_lane: "capture",
      release: :explicit
    }

    assert %{status: :rejected} = ctx.a.(request("echo", [%{"buffer" => local}]))
    assert history(ctx.book) == []
  end

  test "P3 completed work with a bad typed value is quarantined before reuse", ctx do
    checked = start("typed", ctx.book, :typed)

    assert %{
             status: :completed,
             result_validity: :invalid,
             resource_safety: :quarantine,
             value: nil,
             error: %{code: :invalid_foreign_result}
           } = checked.(request("echo", "bad"))

    assert %{status: :rejected} = checked.(request("echo", 42))
    assert [{"typed", _, "bad"}] = history(ctx.book)
  end

  for fault <- ~w(drop wrong wrong_request wrong_trace crash park) do
    @fault fault
    test "P3 #{fault} after marker cannot trigger replay or false success", ctx do
      req = request(@fault, "one", if(@fault == "park", do: 500, else: 5_000))
      result = ctx.a.(req)
      assert result.status == :unknown
      assert Outcome.valid_for?(result, req)
      assert %{status: :rejected} = ctx.a.(request("echo", "unsafe"))
      assert [{"a", id, "one"}] = history(ctx.book)
      assert id == req.attempt_id
      assert %{status: :completed} = ctx.b.(request("echo", "safe"))
    end
  end

  test "P3 caller disappears after effect and a late reply cannot settle another call", ctx do
    parent = self()
    {pid, ref} = spawn_monitor(fn -> send(parent, {:unexpected, ctx.a.(request("park", 1))}) end)
    assert_receive {:committed, _, peer}
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert %{status: :rejected} = ctx.a.(request("echo", 2))
    send(peer, :reply)
    assert %{status: :completed, value: 3} = ctx.b.(request("echo", 3))
    assert [{"a", _, 1}, {"b", _, 3}] = history(ctx.book)
  end
end
