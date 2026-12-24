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
    scope = %Scope{
      authority_id: "host",
      authority_epoch: "epoch",
      domain_id: "b",
      domain_epoch: "guest",
      id: "scope",
      owner_id: "owner"
    }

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
    scope_a = %Scope{
      authority_id: "host",
      authority_epoch: "e",
      domain_id: "a",
      domain_epoch: "g",
      id: "s",
      owner_id: "o"
    }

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
    scope = %Scope{
      authority_id: "host",
      authority_epoch: "e",
      domain_id: "missing",
      domain_epoch: "g",
      id: "s",
      owner_id: "o"
    }

    state = Model.new([worker("a")], [])
    assert {:error, :scope_worker_unavailable, ^state} = Model.offer(state, :one, scope)
  end

  test "permanently excluded scoped work is discoverable and new offers fail immediately" do
    scope = %Scope{
      authority_id: "host",
      authority_epoch: "e",
      domain_id: "a",
      domain_epoch: "g",
      id: "s",
      owner_id: "o"
    }

    state = Model.new([worker("a"), worker("b")], max_active: 2, max_queue: 2)
    {:dispatch, state, _} = Model.offer(state, :active, scope)
    {:queued, state} = Model.offer(state, :queued, scope)
    state = Model.exclude_member(state, worker("a"))
    assert Model.unavailable_scopes(state) == [:queued]
    assert {:error, :scope_worker_unavailable, ^state} = Model.offer(state, :new, scope)
    assert {:dispatch, _, target} = Model.offer(state, :unrelated, nil)
    assert target == worker("b")
  end

  test "temporary contention preserves original queue order and capacity" do
    state = Model.new([worker("a")], max_active: 1, max_queue: 2)
    {:dispatch, state, _} = Model.offer(state, :first, nil)
    {:queued, state} = Model.offer(state, :second, nil)
    assert {:queued, state} = Model.defer(state, :first, nil, nil)
    assert Enum.map(state.queue, &elem(&1, 0)) == [:first, :second]
    assert {:error, :queue_full, ^state} = Model.offer(state, :third, nil)
    assert {next, [{:first, _}]} = Model.refresh(state)
    assert map_size(next.active) == 1
  end

  test "unavailable queued operation does not block a different available operation" do
    target = worker("a")
    state = Model.new([target], max_queue: 2, observe?: true)

    facts = %Snakepit.Core.Eligibility{
      authority_id: "host",
      worker_id: "a",
      readiness: :workload_ready,
      admission: :available,
      capabilities: %{
        "capability_schema" => "snakepit.capabilities/1",
        "operations" => %{"available" => true}
      }
    }

    state = Model.update_eligibility(state, target, facts)
    assert {:queued, state} = Model.offer(state, :unavailable, nil, {nil, "unavailable"})
    assert {:dispatch, next, ^target} = Model.offer(state, :available, nil, {nil, "available"})
    assert Enum.map(next.queue, &elem(&1, 0)) == [:unavailable]
  end

  test "deferred scope keeps its order without holding a different free member" do
    scope = %Scope{
      authority_id: "host",
      authority_epoch: "e",
      domain_id: "a",
      domain_epoch: "g",
      id: "s",
      owner_id: "o"
    }

    state = Model.new([worker("a"), worker("b")], max_active: 2, max_queue: 2)
    {:dispatch, state, _} = Model.offer(state, :scoped, scope)
    {:queued, state} = Model.defer(state, :scoped, scope, nil)
    state = %{state | cursor: 0}
    assert {:dispatch, next, target} = Model.offer(state, :unrelated, nil)
    assert target == worker("b")
    assert Enum.map(next.queue, &elem(&1, 0)) == [:scoped]
  end
end
