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

      if Agent.get(opts[:store], &Map.get(&1, :block_persist, false)) do
        send(opts[:test], {:persistence_blocked, self()})

        receive do
          :continue_persistence -> :ok
        end
      end

      :ok
    end

    def inspect(_intent, opts) do
      send(opts[:test], {:inspection_entered, self()})

      if Agent.get(opts[:store], &Map.get(&1, :block_inspect, false)) do
        send(opts[:test], {:inspection_blocked, self()})

        receive do
          :continue_inspection -> :ok
        end
      end

      Agent.get(opts[:store], &{:ok, &1.workload})
    end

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
    assert :quarantined == LifecycleBarrier.await(lifecycle, :quarantined)
    assert Lifecycle.status(lifecycle).capacity_owned
    Agent.update(store, &%{&1 | proof: true})
    Lifecycle.retire(lifecycle, :retry_reclamation)
    assert_receive {:reclaim, _}
    assert :gone == LifecycleBarrier.await(lifecycle, :gone)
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
    assert :gone == LifecycleBarrier.await(lifecycle, :gone)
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
    assert :quarantined == LifecycleBarrier.await(lifecycle, :quarantined)
    assert Lifecycle.status(lifecycle).capacity_owned
    assert Process.alive?(lifecycle)
    refute_received :launched

    Agent.update(store, &%{&1 | proof: true})
    Lifecycle.retire(lifecycle, :retry_reclamation)
    assert :gone == LifecycleBarrier.await(lifecycle, :gone)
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

  test "orderly cleanup expiry retains the original worker and fences a replacement controller" do
    store =
      start_supervised!(
        {Agent,
         fn ->
           %{workload: :absent, proof: true, block_reclaim: true}
         end}
      )

    intent = %{id: "bounded-shutdown-slot"}

    spec =
      Lifecycle.child_spec(
        provider: Provider,
        provider_options: [store: store, test: self()],
        intent: intent,
        shutdown_timeout_ms: 20
      )

    lifecycle = start_supervised!(spec)

    assert_receive :launched
    monitor = Process.monitor(lifecycle)

    stop_supervised!(Lifecycle)

    assert_receive {:reclamation_blocked, controller}
    assert_receive {:DOWN, ^monitor, :process, ^lifecycle, :shutdown}
    on_exit(fn -> send(controller, :continue_reclamation) end)
    assert Process.alive?(controller)
    assert Agent.get(store, & &1.intent) == intent
    assert {:present, _} = Agent.get(store, & &1.workload)
    replacement = start_supervised!(spec)

    assert %{
             phase: :quarantined,
             capacity_owned: true,
             effect_charged: true,
             last_error: %{code: :effect_pending}
           } = Lifecycle.status(replacement)

    refute_received :launched
    worker_monitor = Process.monitor(controller)
    [prepared] = elem(spec.start, 2)
    {_, effect_owner, _} = prepared[:effect_owner]
    :erlang.trace(effect_owner, true, [:send])
    send(controller, :continue_reclamation)
    assert_receive {:DOWN, ^worker_monitor, :process, ^controller, :normal}, 1000

    assert_receive {:trace, ^effect_owner, event,
                    {:lifecycle_effect_complete, _, ^controller, :normal, _}, ^lifecycle},
                   1000

    assert event in [:send, :send_to_non_existing_process]
    :erlang.trace(effect_owner, false, [:send])
    assert Lifecycle.status(replacement).capacity_owned
    assert :ok = Lifecycle.retire(replacement, :original_scope_reconciliation)
    assert :gone == LifecycleBarrier.await(replacement, :gone)
    refute_received :launched
  end

  test "blocked persistence leaves startup control responsive and expires without late launch" do
    registry = start_supervised!({Registry, keys: :unique, name: __MODULE__.StartupRegistry})
    assert is_pid(registry)

    store =
      start_supervised!({Agent, fn -> %{workload: :absent, proof: true, block_persist: true} end})

    name = {:via, Registry, {__MODULE__.StartupRegistry, make_ref()}}

    options =
      Lifecycle.prepare(
        name: name,
        provider: Provider,
        intent: %{id: "held-persist"},
        provider_options: [store: store, test: self()],
        start_timeout: 5000
      )

    starting =
      Task.async(fn ->
        result = Lifecycle.start_link(options)
        if match?({:ok, _}, result), do: Process.unlink(elem(result, 1))
        result
      end)

    assert_receive {:persistence_blocked, worker}, 1000
    lifecycle = GenServer.whereis(name)

    on_exit(fn ->
      send(worker, :continue_persistence)
      if Process.alive?(lifecycle), do: GenServer.stop(lifecycle)
    end)

    assert %{
             phase: :starting,
             effect_capacity: 1,
             effect_charged: true,
             pending_effect: %{kind: :startup},
             startup: %{deadline: original}
           } = Lifecycle.status(lifecycle)

    %{task: %{token: token}} = :sys.get_state(lifecycle)
    send(lifecycle, {:effect_deadline, token})
    assert {:ok, ^lifecycle} = Task.await(starting, 1000)

    assert %{startup: %{deadline: ^original, expired: true}, effect_charged: true} =
             Lifecycle.status(lifecycle)

    assert {:error, %{code: :launch_proof_unavailable}} = Lifecycle.launch_proof(lifecycle)
    assert :ok = Lifecycle.retire(lifecycle, :stop_while_persisting)
    assert Process.alive?(worker)
    refute_received :launched
    monitor = Process.monitor(worker)
    send(worker, :continue_persistence)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 1000
    assert :gone == LifecycleBarrier.await(lifecycle, :gone)

    assert %{startup: %{deadline: ^original, expired: true, result: {:error, _}}} =
             Lifecycle.status(lifecycle)

    refute_received :launched
  end

  test "authority loss does not free a blocked reclamation worker or accept its late proof" do
    store =
      start_supervised!({Agent, fn -> %{workload: :absent, proof: true, block_reclaim: true} end})

    lifecycle =
      start_supervised!(
        {Lifecycle,
         provider: Provider,
         intent: %{id: "authority-held"},
         provider_options: [store: store, test: self()]}
      )

    assert_receive :launched
    assert :ok = Lifecycle.retire(lifecycle, :first)
    assert_receive {:reclamation_blocked, worker}, 1000
    on_exit(fn -> send(worker, :continue_reclamation) end)
    assert :ok = Lifecycle.authority_lost(lifecycle)

    assert %{
             phase: :quarantined,
             capacity_owned: true,
             authority_valid: false,
             effect_charged: true,
             pending_effect: %{kind: :cleanup}
           } = Lifecycle.status(lifecycle)

    assert :ok = Lifecycle.retire(lifecycle, :duplicate)
    assert Process.alive?(worker)
    refute_received {:reclamation_blocked, _}
    monitor = Process.monitor(worker)
    send(worker, :continue_reclamation)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 1000
    await_effect_retired(lifecycle)

    assert %{
             phase: :quarantined,
             capacity_owned: true,
             authority_valid: false,
             pending_effect: nil,
             effect_charged: false
           } = Lifecycle.status(lifecycle)
  end

  test "original Runtime root loss during authority lookup prevents the next cleanup effect" do
    store =
      start_supervised!(
        {Agent, fn -> %{workload: :absent, proof: true, hold_authority: false} end}
      )

    root =
      spawn(fn ->
        receive do
          :finish -> :ok
        end
      end)

    observer = self()

    check = fn ->
      if Agent.get(store, & &1.hold_authority) do
        send(observer, {:root_authority_entered, self()})

        receive do
          :authority_returned -> :ok
        end
      end

      true
    end

    lifecycle =
      start_supervised!(
        {Lifecycle,
         provider: Provider,
         intent: %{id: "root-authority"},
         runtime_authority: root,
         provider_options: [store: store, test: self(), authority_check: check]}
      )

    assert_receive :launched
    Agent.update(store, &%{&1 | hold_authority: true})
    assert :ok = Lifecycle.retire(lifecycle, :original_cleanup)
    assert_receive {:root_authority_entered, original_worker}, 1000

    on_exit(fn ->
      send(original_worker, :authority_returned)
      send(root, :finish)
    end)

    root_down = Process.monitor(root)
    send(root, :finish)
    assert_receive {:DOWN, ^root_down, :process, ^root, :normal}, 1000
    assert %{effect_charged: true, capacity_owned: true} = Lifecycle.status(lifecycle)
    worker_down = Process.monitor(original_worker)
    send(original_worker, :authority_returned)
    assert_receive {:DOWN, ^worker_down, :process, ^original_worker, :normal}, 1000
    await_effect_retired(lifecycle)

    assert %{phase: :quarantined, capacity_owned: true, effect_charged: false} =
             Lifecycle.status(lifecycle)

    assert match?({:present, _}, Agent.get(store, & &1.workload))
    refute_received {:reclaim, _}
    assert :ok = Lifecycle.retire(lifecycle, :same_dead_root)
    await_effect_retired(lifecycle)
    refute_received {:root_authority_entered, _}
    refute_received {:reclaim, _}
  end

  defp await_effect_retired(lifecycle) do
    ref = make_ref()

    observer = fn parent, event, _ ->
      if match?({:noreply, %{task: nil}}, event), do: send(parent, ref)
      parent
    end

    :ok = :sys.install(lifecycle, {observer, self()})

    try do
      if :sys.get_state(lifecycle).task != nil, do: assert_receive(^ref, 1000)
    after
      :sys.remove(lifecycle, observer)
    end
  end
end
