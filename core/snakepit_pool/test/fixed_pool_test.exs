defmodule Snakepit.FixedPoolTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Eligibility, Operation, OperationRef, Outcome, Request, Target, Trace}
  alias Snakepit.Pool
  alias Snakepit.Pool.Inbox
  alias Snakepit.Pool.TestSignals

  defmodule Executor do
    @behaviour Snakepit.Core.Executor
    def invoke(_target, request, opts) do
      {grant, deadline} = opts[:reservation]
      token = :erlang.alias()
      send(grant, {:claim, grant, self(), token, request})

      receive do
        {^token, result} ->
          :erlang.unalias(token)
          result
      after
        max(0, deadline - System.monotonic_time(:millisecond)) ->
          :erlang.unalias(token)
          Outcome.unknown(request, :deadline)
      end
    end
  end

  defmodule Member do
    use GenServer
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    def init(opts),
      do:
        {:ok,
         %{
           inbox: Snakepit.Pool.Inbox.new(1),
           observer: opts[:observer],
           hold: opts[:hold],
           reservation: nil
         }}

    def handle_call(:inbox, _, state), do: {:reply, state.inbox, state}

    def handle_call(:release, _, state) do
      Snakepit.Pool.Inbox.release(elem(state.inbox, 0), 0)
      {:reply, :ok, state}
    end

    def handle_info({:inbox, slot, wake}, state) do
      case Snakepit.Pool.Inbox.take(state.inbox, slot, wake) do
        {_, :hold} ->
          send(state.observer, {:held, self()})
          {:noreply, state}

        {pool, {:reserve, ticket, owner, _key, deadline}} ->
          grant = :erlang.alias([:reply])
          send(pool, {:grant, ticket, self(), [reservation: {grant, deadline}]})
          {:noreply, %{state | reservation: {pool, ticket, owner, grant}}}

        nil ->
          {:noreply, state}
      end
    end

    def handle_info(
          {:claim, grant, owner, token, request},
          %{reservation: {pool, ticket, owner, grant}} = state
        ) do
      send(state.observer, {:claimed, self(), ticket})

      if state.hold do
        {:noreply, state}
      else
        send(token, {token, Outcome.completed(request, request.operation.payload)})
        send(pool, {:disposition, ticket, self(), :resolved})
        Snakepit.Pool.Inbox.release(elem(state.inbox, 0), 0)
        {:noreply, %{state | reservation: nil}}
      end
    end
  end

  defp member(id, hold \\ false) do
    pid = start_supervised!({Member, observer: self(), hold: hold}, id: id)
    target = %Target{authority_id: "authority", selector: {:worker, id}}

    ref =
      OperationRef.new(
        "operation",
        "c796d37c6d491e8f0c6e9b83eed34c15c0f377f9f0f3cbb3216fbbf776da6325"
      )

    %{
      pid: pid,
      target: target,
      executor: Executor,
      inbox: GenServer.call(pid, :inbox),
      refs: MapSet.new([ref]),
      bindings: %{ref => "binding"},
      eligibility: %Eligibility{
        authority_id: "authority",
        worker_id: id,
        readiness: :workload_ready,
        admission: :available,
        catalog_id: "catalog"
      }
    }
  end

  defp request do
    %Request{
      request_id: "request",
      attempt_id: "attempt",
      budget_ms: 5000,
      trace: %Trace{trace_id: "trace", span_id: "span"},
      operation: %Operation{namespace: "example", name: "echo", payload: "value"}
    }
  end

  test "busy fixed endpoint queues under original deadline and eventually progresses" do
    member = member("busy")
    assert Inbox.post(member.inbox, :hold)
    assert_receive {:held, _}
    pool = start_supervised!({Pool, members: [member], max_queue: 1})
    caller = Task.async(fn -> Pool.invoke(pool, request()) end)
    TestSignals.await(pool, &(length(&1.model.queue) == 1))
    refute_receive {:claimed, _, _}, 0
    :ok = GenServer.call(member.pid, :release)
    assert %Outcome{status: :completed, value: "value"} = Task.await(caller)
    assert_receive {:claimed, _, _}
  end

  test "deleted inbox is unavailable while occupied inbox is only busy" do
    inbox = Inbox.new(1)
    assert Inbox.try_post(inbox, :one) == :accepted
    assert Inbox.try_post(inbox, :two) == :busy
    :ets.delete(elem(inbox, 0))
    assert Inbox.try_post(inbox, :three) == :unavailable
  end

  test "conflicting bindings under one fixed catalog pin fail before admission" do
    a = member("a")
    b = member("b")
    [ref] = Map.keys(b.bindings)

    assert_raise ArgumentError, ~r/conflicting binding/, fn ->
      Pool.init(members: [a, %{b | bindings: %{ref => "other"}}])
    end

    {:ok, pid} = Pool.start_link(members: [a, b])
    GenServer.stop(pid)
  end

  test "endpoint DOWN retains exact granted debt until matching disposition" do
    member = member("lost", true)
    pool = start_supervised!({Pool, members: [member], max_queue: 0})
    caller = Task.async(fn -> Pool.invoke(pool, request()) end)
    assert_receive {:claimed, endpoint, ticket}
    stop_supervised!("lost")
    state = TestSignals.await(pool, &(map_size(&1.debt) == 1))

    assert %{
             ticket: ^ticket,
             member: ^endpoint,
             target: target,
             request: "request",
             cause: :member_down
           } = state.debt[ticket]

    assert target == member.target
    send(pool, {:disposition, make_ref(), endpoint, :resolved})
    assert %{unresolved: 1} = Pool.status(pool)
    send(pool, {:disposition, ticket, endpoint, :retired})
    assert %{unresolved: 0} = Pool.status(pool)
    Task.shutdown(caller, :brutal_kill)
  end
end
