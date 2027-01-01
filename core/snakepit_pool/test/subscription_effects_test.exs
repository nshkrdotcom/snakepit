defmodule Snakepit.Pool.SubscriptionEffectsTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Eligibility, Outcome, Target}
  alias Snakepit.Pool.{Model, Subscriptions, TestSignals}

  defmodule Executor do
    @behaviour Snakepit.Core.Executor
    def invoke(_, request, _), do: Outcome.completed(request, nil)
    def describe(_, _), do: {:error, :not_used}

    def subscribe(target, subscriber, opts) do
      send(opts[:observer], {:subscription_entered, target, self(), subscriber})

      receive do
        {:return, value} -> value
      end
    end

    def unsubscribe(target, token, opts) do
      send(
        opts[:observer],
        {:unsubscribe_entered, target, token, self(), opts[:observation_peer]}
      )

      receive do
        :retired -> :ok
      end
    end
  end

  defp target(id), do: %Target{authority_id: "host", selector: {:worker, id}}

  defp facts(target, seq \\ 0) do
    {authority, worker} = Model.identity(target)

    %Eligibility{
      authority_id: authority,
      worker_id: worker,
      observed_seq: seq,
      readiness: :workload_ready,
      admission: :available
    }
  end

  defp peer,
    do:
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

  defp spec(workers),
    do:
      Snakepit.Pool.child_spec(
        workers: workers,
        executor: Executor,
        executor_options: [observer: self()]
      )

  defp no_effect,
    do: {:error, Snakepit.Core.Error.new(:refused, "", %{"observation" => "not_started"})}

  test "held subscription cannot block control or a sibling and early updates need the actual token" do
    slow = target("slow")
    fast = target("fast")
    pool = start_supervised!(spec([slow, fast]))
    assert_receive {:subscription_entered, ^slow, held, ^pool}
    assert_receive {:subscription_entered, ^fast, ready, ^pool}

    on_exit(fn ->
      send(held, {:return, no_effect()})
      send(ready, {:return, no_effect()})
    end)

    lane = :sys.get_state(pool).subscription_owner
    remote = peer()
    on_exit(fn -> send(remote, :stop) end)
    token = make_ref()
    send(pool, {:snakepit_eligibility, token, facts(fast, 4)})
    send(ready, {:return, {:ok, token, remote, facts(fast)}})

    TestSignals.await(
      pool,
      &match?(%Eligibility{observed_seq: 4}, &1.model.eligibility[Model.key(fast)])
    )

    assert %{subscription_effects: %{capacity: 2, workers: 1, active: 1}} =
             Snakepit.Pool.status(pool)

    assert :ok = Snakepit.Pool.exclude_member(pool, slow)
    assert Process.alive?(held)
    assert :ok = stop_supervised(Snakepit.Pool)
    assert_receive {:unsubscribe_entered, ^fast, ^token, cleanup, ^remote}
    send(cleanup, :retired)
    send(held, {:return, no_effect()})
    TestSignals.await(lane.pid, &(&1.rows == %{}))
  end

  test "a returned message, original expiry and Pool restart do not free a live callback" do
    target = target("held")
    child = spec([target])
    {:ok, supervisor} = Supervisor.start_link([child], strategy: :one_for_one)
    Process.unlink(supervisor)
    on_exit(fn -> if Process.alive?(supervisor), do: Supervisor.stop(supervisor) end)
    [{_, first, _, _}] = Supervisor.which_children(supervisor)
    assert_receive {:subscription_entered, ^target, worker, ^first}
    on_exit(fn -> send(worker, {:return, no_effect()}) end)
    lane = :sys.get_state(first).subscription_owner
    key = Model.key(target)
    row = :sys.get_state(lane.pid).rows[key]
    # A result signal on its own is not actual worker retirement.
    send(lane.pid, {:subscription_result, row.result_tag, {:no_effect, :refused}})
    :sys.get_state(lane.pid)
    assert %{workers: 1, pending: 1} = Subscriptions.snapshot(lane)
    TestSignals.await(lane.pid, & &1.rows[key].expired)
    assert %{workers: 1, retained: 1} = Subscriptions.snapshot(lane)
    assert :ok = Supervisor.terminate_child(supervisor, Snakepit.Pool)
    {:ok, second} = Supervisor.restart_child(supervisor, Snakepit.Pool)
    assert :sys.get_state(second).subscription_owner == lane
    assert :ok = Snakepit.Pool.exclude_member(second, target)
    assert Process.alive?(worker)
    refute_receive {:subscription_entered, ^target, _, ^second}, 0
    remote = peer()
    on_exit(fn -> send(remote, :stop) end)
    token = make_ref()
    send(worker, {:return, {:ok, token, remote, facts(target)}})
    assert_receive {:unsubscribe_entered, ^target, ^token, cleanup, ^remote}
    on_exit(fn -> send(cleanup, :retired) end)
    assert %{workers: 1, retained: 1} = Subscriptions.snapshot(lane)
    refute_receive {:subscription_entered, ^target, _, ^second}, 0
    send(cleanup, :retired)
    assert_receive {:subscription_entered, ^target, replacement, ^second}, 5000
    on_exit(fn -> send(replacement, {:return, no_effect()}) end)
    assert %{workers: 1, pending: 1} = Subscriptions.snapshot(lane)
    Supervisor.stop(supervisor)
    send(replacement, {:return, no_effect()})
    TestSignals.await(lane.pid, &(&1.rows == %{}))
  end

  test "invalid peer cleanup is charged until its original callback actually exits" do
    target = target("invalid")
    pool = start_supervised!(spec([target]))
    assert_receive {:subscription_entered, ^target, worker, ^pool}
    on_exit(fn -> send(worker, {:return, no_effect()}) end)
    remote = peer()
    on_exit(fn -> send(remote, :stop) end)
    token = make_ref()
    send(worker, {:return, {:ok, token, remote, facts(target("different"))}})
    assert_receive {:unsubscribe_entered, ^target, ^token, cleanup, ^remote}
    on_exit(fn -> send(cleanup, :retired) end)
    assert :ok = Snakepit.Pool.exclude_member(pool, target)

    assert %{subscription_effects: %{capacity: 1, workers: 1, retained: 1}} =
             Snakepit.Pool.status(pool)

    owner = :sys.get_state(pool).subscription_owner
    TestSignals.await(owner.pid, & &1.rows[Model.key(target)].timeout_observed)
    assert Process.alive?(cleanup)
    assert %{subscription_effects: %{workers: 1, retained: 1}} = Snakepit.Pool.status(pool)
    send(cleanup, :retired)
    assert_receive {:subscription_entered, ^target, replacement, ^pool}, 5000
    on_exit(fn -> send(replacement, {:return, no_effect()}) end)
    assert :ok = stop_supervised(Snakepit.Pool)
    send(replacement, {:return, no_effect()})
    TestSignals.await(owner.pid, &(&1.rows == %{}))
  end
end
