defmodule Snakepit.Worker.LifecycleTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.Error
  alias Snakepit.Worker.Lifecycle

  defmodule Provider do
    import Kernel, except: [inspect: 2]
    @behaviour Snakepit.Worker.Lifecycle.Provider
    def reconcile(_opts), do: :ok

    def persist_intent(intent, opts) do
      Agent.update(opts[:store], &Map.put(&1, :intent, intent))
      send(opts[:test], :intent_persisted)
      :ok
    end

    def inspect(_intent, opts), do: Agent.get(opts[:store], &{:ok, &1.workload})

    def launch(_intent, opts) do
      assert_intent = Agent.get(opts[:store], &Map.has_key?(&1, :intent))

      if assert_intent do
        receipt = %{container_id: "contained-workload", launch_id: "launch-receipt"}
        Agent.update(opts[:store], &Map.put(&1, :workload, {:present, receipt}))
        send(opts[:test], :launched)
        {:ok, receipt}
      else
        {:error, Error.new(:intent_missing)}
      end
    end

    def reclaim(_intent, receipt, _reason, opts) do
      send(opts[:test], {:reclaim, receipt})

      if Agent.get(opts[:store], &Map.get(&1, :block_reclaim, false)) do
        send(opts[:test], {:reclamation_blocked, self()})

        receive do
          :continue_reclamation -> :ok
        end
      end

      if Agent.get(opts[:store], & &1.proof) do
        Agent.update(opts[:store], &Map.put(&1, :workload, :absent))
        {:ok, :gone}
      else
        {:error, Error.new(:reclamation_unproven)}
      end
    end
  end

  test "intent precedes launch and capacity stays held until reclamation is proved" do
    store = start_supervised!({Agent, fn -> %{workload: :absent, proof: false} end})

    lifecycle =
      start_supervised!(
        {Lifecycle,
         provider: Provider,
         provider_options: [store: store, test: self()],
         intent: %{id: "slot-a", command: ["guest"]}}
      )

    assert_receive :intent_persisted
    assert_receive :launched
    Lifecycle.retire(lifecycle, :test_uncertainty)
    assert_receive {:reclaim, _}
    assert eventually(fn -> Lifecycle.status(lifecycle).phase == :quarantined end)
    assert Lifecycle.status(lifecycle).capacity_owned
    Agent.update(store, &%{&1 | proof: true})
    Lifecycle.retire(lifecycle, :retry_reclamation)
    assert_receive {:reclaim, _}
    assert eventually(fn -> Lifecycle.status(lifecycle).phase == :gone end)
    refute Lifecycle.status(lifecycle).capacity_owned
  end

  test "endpoint death triggers cleanup independently of any pool process" do
    store = start_supervised!({Agent, fn -> %{workload: :absent, proof: true} end})

    lifecycle =
      start_supervised!(
        {Lifecycle,
         provider: Provider,
         provider_options: [store: store, test: self()],
         intent: %{id: "slot-b", command: ["guest"]}}
      )

    parent = self()

    endpoint =
      spawn(fn ->
        send(
          parent,
          {:attached,
           Lifecycle.attach(lifecycle, self(), %{
             incarnation_id: "incarnation",
             launch_verified: true
           })}
        )

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:attached, :ok}
    Process.exit(endpoint, :kill)
    assert_receive {:reclaim, _}
    assert eventually(fn -> Lifecycle.status(lifecycle).phase == :gone end)
  end

  test "unproved recovery keeps custody and prevents a new launch" do
    receipt = %{container_id: "previous-workload", launch_id: "previous-launch"}
    store = start_supervised!({Agent, fn -> %{workload: {:present, receipt}, proof: false} end})

    lifecycle =
      start_supervised!(
        {Lifecycle,
         provider: Provider,
         provider_options: [store: store, test: self()],
         intent: %{id: "recover-slot"}}
      )

    assert_receive {:reclaim, ^receipt}
    assert eventually(fn -> Lifecycle.status(lifecycle).phase == :quarantined end)
    assert Lifecycle.status(lifecycle).capacity_owned
    assert Process.alive?(lifecycle)
    refute_received :launched

    Agent.update(store, &%{&1 | proof: true})
    Lifecycle.retire(lifecycle, :retry_reclamation)
    assert eventually(fn -> Lifecycle.status(lifecycle).phase == :gone end)
    refute_received :launched
  end

  test "orderly supervisor stop attempts reclamation while the provider is still available" do
    store = start_supervised!({Agent, fn -> %{workload: :absent, proof: true} end})

    start_supervised!(
      {Lifecycle,
       provider: Provider,
       provider_options: [store: store, test: self()],
       intent: %{id: "shutdown-slot"}}
    )

    assert_receive :launched

    stop_supervised!(Lifecycle)

    assert_receive {:reclaim, _}
    assert Agent.get(store, & &1.workload) == :absent
  end

  test "failed orderly reclamation retains the durable intent and workload evidence" do
    store = start_supervised!({Agent, fn -> %{workload: :absent, proof: false} end})
    intent = %{id: "unproved-shutdown-slot"}

    start_supervised!(
      {Lifecycle,
       provider: Provider, provider_options: [store: store, test: self()], intent: intent}
    )

    assert_receive :launched

    stop_supervised!(Lifecycle)

    assert_receive {:reclaim, _}
    assert Agent.get(store, & &1.intent) == intent
    assert {:present, _} = Agent.get(store, & &1.workload)
  end

  test "the orderly cleanup budget stops only the controller task and retains recovery evidence" do
    store =
      start_supervised!(
        {Agent,
         fn ->
           %{workload: :absent, proof: true, block_reclaim: true}
         end}
      )

    intent = %{id: "bounded-shutdown-slot"}

    lifecycle =
      start_supervised!(
        {Lifecycle,
         provider: Provider,
         provider_options: [store: store, test: self()],
         intent: intent,
         shutdown_timeout_ms: 20}
      )

    assert_receive :launched
    monitor = Process.monitor(lifecycle)

    stop_supervised!(Lifecycle)

    assert_receive {:reclamation_blocked, controller}
    assert_receive {:DOWN, ^monitor, :process, ^lifecycle, :shutdown}
    refute Process.alive?(controller)
    assert Agent.get(store, & &1.intent) == intent
    assert {:present, _} = Agent.get(store, & &1.workload)
  end

  defp eventually(fun, attempts \\ 100)
  defp eventually(_fun, 0), do: false

  defp eventually(fun, attempts) do
    if fun.(),
      do: true,
      else:
        (
          Process.sleep(1)
          eventually(fun, attempts - 1)
        )
  end
end
