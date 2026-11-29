defmodule Snakepit.Pool.ModelTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Scope, Target}
  alias Snakepit.Pool.Model

  defp worker(id), do: %Target{authority_id: "host", selector: {:worker, id}}

  test "direct admission needs no queue and queued cancellation physically removes an entry" do
    state = Model.new([worker("a")], max_active: 1, max_queue: 1)
    assert {:dispatch, state, target} = Model.offer(state, :first, nil)
    assert target == worker("a")
    assert {:queued, state} = Model.offer(state, :second, nil)
    assert {:error, :queue_full, _} = Model.offer(state, :third, nil)
    state = Model.remove(state, :second)
    assert state.queue == []
    assert {:queued, state} = Model.offer(state, :third, nil)
    assert {state, [{:third, _}]} = Model.finish(state, :first)
    assert map_size(state.active) == 1
  end

  test "scope selects its endpoint without a pool affinity registry" do
    scope = %Scope{authority_id: "host", authority_epoch: "epoch", worker_id: "b",
      incarnation_id: "guest", id: "scope", owner_id: "owner"}
    state = Model.new([worker("a"), worker("b")], max_active: 2, max_queue: 2)
    assert {:dispatch, _, target} = Model.offer(state, :request, scope)
    assert target == worker("b")
    assert {:dispatch, _, ^target} = Model.offer(state, :after_restart, scope)
  end

  test "bounded admission and round robin selection are per instance" do
    a = Model.new([worker("a"), worker("b")], max_active: 1, max_queue: 0)
    b = Model.new([worker("a"), worker("b")], max_active: 2, max_queue: 3)
    assert {:dispatch, a, _} = Model.offer(a, :one, nil)
    assert {:error, :queue_full, _} = Model.offer(a, :two, nil)
    assert {:dispatch, b, _} = Model.offer(b, :one, nil)
    assert {:dispatch, _, _} = Model.offer(b, :two, nil)
  end

  test "a blocked scoped queue does not prevent an idle member receiving work" do
    scope_a = %Scope{authority_id: "host", authority_epoch: "e", worker_id: "a",
      incarnation_id: "g", id: "s", owner_id: "o"}
    state = Model.new([worker("a"), worker("b")], max_active: 2, max_queue: 1)
    assert {:dispatch, state, _} = Model.offer(state, :active_a, scope_a)
    assert {:queued, state} = Model.offer(state, :queued_a, scope_a)
    assert {:dispatch, state, target} = Model.offer(state, :available_b, nil)
    assert target == worker("b")
    assert length(state.queue) == 1
    assert map_size(state.active) == 2
  end

  test "members are validated before any queue or process is allocated" do
    invalid = %Target{authority_id: "", selector: {:worker, "bad"}}
    assert_raise ArgumentError, fn -> Model.new([invalid], []) end
  end

  test "a scope outside membership is rejected before dispatch" do
    scope = %Scope{authority_id: "host", authority_epoch: "e", worker_id: "missing",
      incarnation_id: "g", id: "s", owner_id: "o"}
    state = Model.new([worker("a")], [])
    assert {:error, :scope_worker_unavailable, ^state} = Model.offer(state, :one, scope)
  end
end
