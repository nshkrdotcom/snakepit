defmodule Snakepit.Pool.ModelTest do
  use ExUnit.Case, async: true
  alias Snakepit.Contract.{Error, Handle, Limits, Operation, Outcome, Request, Route, Scope}
  alias Snakepit.Pool.Model

  defp route(slot, generation \\ "one"),
    do: %Route{authority: "host", pool: "cpu", epoch: "epoch", slot: slot, generation: generation}

  defp scope(id),
    do: %Scope{id: id, authority: "host", pool: "cpu", epoch: "epoch"}

  defp request(id, scope, opts \\ []) do
    %Request{
      id: id,
      scope: scope,
      deadline_ms: opts[:deadline] || 50,
      operation: %Operation{
        dialect: "example",
        version: 1,
        opcode: "invoke",
        payload: opts[:value]
      },
      bytes: 8,
      requires: []
    }
  end

  defp start_worker(model, route) do
    {model, []} = Model.step(model, {:provision, route}, 0)
    Model.step(model, {:ready, route, %{dialects: %{"example" => [1]}, capabilities: []}}, 0)
  end

  defp new, do: Model.new("host", "cpu", "epoch", %Limits{})
  defp result(value), do: %Outcome{status: :completed, value: value}

  test "two first requests bind once, queue behind the bound worker and allow other scopes through" do
    a = route("a")
    b = route("b")
    s = scope("session")
    {m, []} = start_worker(new(), a)
    {m, []} = start_worker(m, b)
    {m, []} = Model.step(m, {:open, s}, 0)
    r1 = request("first", s)
    r2 = request("next", s)
    r3 = request("other", nil)
    {m, [{:dispatch, ^a, t1, ^r1}]} = Model.step(m, {:submit, r1}, 0)
    {m, []} = Model.step(m, {:submit, r2}, 1)
    {m, [{:dispatch, ^b, _, ^r3}]} = Model.step(m, {:submit, r3}, 1)

    {_, [{:reply, "first", %Outcome{status: :completed}}, {:dispatch, ^a, _, ^r2}]} =
      Model.step(m, {:completed, a, t1, result("ok")}, 2)
  end

  test "queued work expires without dispatch even when wakeup is delayed" do
    r = request("late", nil, deadline: 8)
    {m, []} = Model.step(new(), {:submit, r}, 1)

    {m, [{:reply, "late", %Outcome{status: :rejected, error: %Error{code: :deadline}}}]} =
      Model.step(m, :tick, 9)

    {_, []} = start_worker(m, route("a"))
  end

  test "deadline beats late result; physical quarantine survives until exact reclamation" do
    a = route("a")
    replacement = route("a", "two")
    s = scope("session")
    {m, []} = start_worker(new(), a)
    {m, []} = Model.step(m, {:open, s}, 0)
    {m, [{:dispatch, ^a, attempt, _}]} = Model.step(m, {:submit, request("r", s)}, 1)
    {m, effects} = Model.step(m, {:completed, a, attempt, result("too late")}, 50)
    assert {:retire, a} in effects

    assert {:reply, "r", %Outcome{status: :unknown, error: %Error{code: :deadline}}} =
             Enum.find(effects, &match?({:reply, _, _}, &1))

    {same, []} = Model.step(m, {:provision, replacement}, 51)
    assert same == m
    {m, [{:closed, ^s}]} = Model.step(m, {:gone, a}, 52)
    {m, []} = Model.step(m, {:provision, replacement}, 53)

    {m, []} =
      Model.step(m, {:ready, replacement, %{dialects: %{"example" => [1]}, capabilities: []}}, 53)

    fresh = request("fresh", nil, deadline: 99)
    {m, [{:dispatch, ^replacement, _, ^fresh}]} = Model.step(m, {:submit, fresh}, 53)
    assert {^m, []} = Model.step(m, {:completed, a, attempt, result("old")}, 54)

    assert {_, [{:reply, "old-scope", %Outcome{status: :rejected}}]} =
             Model.step(m, {:submit, request("old-scope", s, deadline: 99)}, 54)
  end

  test "normal scope close drains the admitted request and requires exact cleanup receipt" do
    a = route("a")
    s = scope("session")
    {m, []} = start_worker(new(), a)
    {m, []} = Model.step(m, {:open, s}, 0)
    {m, [{:dispatch, ^a, t, _}]} = Model.step(m, {:submit, request("inflight", s)}, 1)
    {m, []} = Model.step(m, {:close, s}, 2)
    {m, [_, {:cleanup, ^a, cleanup, ^s}]} = Model.step(m, {:completed, a, t, result(nil)}, 3)
    assert {^m, []} = Model.step(m, {:cleaned, a, "wrong", s}, 4)
    {m, [{:closed, ^s}]} = Model.step(m, {:cleaned, a, cleanup, s}, 5)
    assert m.scopes == %{}
  end

  test "opaque handle from another worker generation is rejected before dispatch" do
    a = route("a")
    s = scope("session")
    {m, []} = start_worker(new(), a)
    {m, []} = Model.step(m, {:open, s}, 0)
    {m, [{:dispatch, ^a, t, _}]} = Model.step(m, {:submit, request("init", s)}, 1)
    {m, [_]} = Model.step(m, {:completed, a, t, result(nil)}, 2)
    handle = %Handle{route: route("a", "other"), scope_id: s.id, id: "o", kind: "object"}

    assert {_, [{:reply, "bad", %Outcome{error: %Error{code: :stale_handle}}}]} =
             Model.step(m, {:submit, request("bad", s, value: %{"nested" => [handle]})}, 3)
  end

  test "cancelled admitted request retires its generation even when a success races back" do
    a = route("a")
    {m, []} = start_worker(new(), a)
    {m, [{:dispatch, ^a, t, _}]} = Model.step(m, {:submit, request("r", nil)}, 1)
    {m, effects} = Model.step(m, {:cancel, "r"}, 2)
    assert {:retire, a} in effects

    assert [{:reply, "r", %Outcome{status: :unknown}}] =
             Enum.filter(effects, &match?({:reply, _, _}, &1))

    assert {^m, []} = Model.step(m, {:completed, a, t, result("late")}, 3)
  end

  test "owner death after normal close has begun immediately retires its admitted work" do
    a = route("a")
    s = scope("session")
    {m, []} = start_worker(new(), a)
    {m, []} = Model.step(m, {:open, s}, 0)
    {m, [_]} = Model.step(m, {:submit, request("r", s)}, 1)
    {m, []} = Model.step(m, {:close, s}, 2)
    {m, effects} = Model.step(m, {:owner_down, s}, 3)
    assert {:retire, a} in effects
    assert m.workers[a.slot].phase == :retiring
    assert m.scopes[s.id].phase == :lost
  end

  test "malformed guest diagnostic or foreign handle inside details retires the exact route" do
    for err <- [
          %Error{code: "unmapped", message: "bad"},
          %Error{
            code: :guest_error,
            message: "bad",
            details: %{"ref" => %Handle{route: route("b"), scope_id: "s", id: "x", kind: "obj"}}
          }
        ] do
      a = route("a")
      {m, []} = start_worker(new(), a)
      {m, [{:dispatch, ^a, t, _}]} = Model.step(m, {:submit, request("r", nil)}, 1)

      {_, effects} =
        Model.step(m, {:completed, a, t, %Outcome{status: :completed, error: err}}, 2)

      assert {:retire, a} in effects

      assert [{:reply, "r", %Outcome{status: :unknown}}] =
               Enum.filter(effects, &match?({:reply, _, _}, &1))
    end
  end

  test "dialect/version must be negotiated even when no optional capability is requested" do
    a = route("a")
    b = route("b")
    s = scope("session")
    {m, []} = Model.step(new(), {:provision, a}, 0)
    {m, []} = Model.step(m, {:ready, a, %{dialects: %{"other" => [1]}, capabilities: []}}, 0)
    {m, []} = start_worker(m, b)
    {m, []} = Model.step(m, {:open, s}, 0)
    r = request("r", s)
    {m, [{:dispatch, ^b, _, ^r}]} = Model.step(m, {:submit, r}, 0)
    assert m.scopes[s.id].route == b
  end

  test "a caller-supplied zero size cannot bypass the bounded pending-byte budget" do
    limits = %Limits{max_pending_bytes: 50}
    m = Model.new("host", "cpu", "epoch", limits)
    r = %{request("tiny", nil, value: String.duplicate("a", 40)) | bytes: 0}

    assert {^m, [{:reply, "tiny", %Outcome{error: %Error{code: :queue_full}}}]} =
             Model.step(m, {:submit, r}, 0)
  end

  test "a second submission cannot settle the original waiter's active request" do
    a = route("a")
    {m, []} = start_worker(new(), a)
    r = request("same", nil)
    {m, [{:dispatch, ^a, t, _}]} = Model.step(m, {:submit, r}, 0)

    assert {^m, [{:submission_error, %Outcome{error: %Error{code: :duplicate_request}}}]} =
             Model.step(m, {:submit, r}, 1)

    assert {_, [{:reply, "same", %Outcome{status: :completed}}]} =
             Model.step(m, {:completed, a, t, result(nil)}, 2)
  end

  test "physical slot ceiling includes retiring and provisional launches" do
    m = Model.new("host", "cpu", "epoch", %Limits{max_workers: 1})
    a = route("a")
    {m, []} = Model.step(m, {:provision, a}, 0)
    assert {^m, []} = Model.step(m, {:provision, route("b")}, 1)
    {m, [{:retire, ^a}]} = Model.step(m, {:lost, a}, 2)
    assert {^m, []} = Model.step(m, {:provision, route("b")}, 3)
  end

  test "verified absence may precede worker DOWN and never authorizes another reply" do
    a = route("a")
    {m, []} = start_worker(new(), a)
    {m, [{:dispatch, ^a, t, _}]} = Model.step(m, {:submit, request("r", nil)}, 1)
    {m, [{:reply, "r", %Outcome{status: :unknown}}]} = Model.step(m, {:gone, a}, 2)
    assert m.workers == %{}
    assert {^m, []} = Model.step(m, {:lost, a}, 3)
    assert {^m, []} = Model.step(m, {:completed, a, t, result(nil)}, 4)
  end

  test "wire value algebra refuses executable terms, unrelated structs and malformed extension versions" do
    assert :ok = Snakepit.Value.validate(%{"empty" => nil, "buf" => {:bytes, <<255>>}})

    for bad <- [self(), fn -> 0 end, :unbounded, {:extension, "a", 0, nil}, %{atom_key: 1}] do
      assert {:error, %Error{}} = Snakepit.Value.validate(bad)
    end
  end
end
