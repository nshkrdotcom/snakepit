defmodule Snakepit.Runtime.Boot do
  @moduledoc false
  use GenServer
  alias Snakepit.Worker.Lifecycle.{Effects, Provider}
  defp now, do: System.monotonic_time(:millisecond)

  def start_link(input),
    do:
      GenServer.start_link(__MODULE__, input,
        name: {:via, Registry, {input.registry, :runtime_boot}}
      )

  @impl true
  def init(input) do
    {:ok, slots} = Registry.meta(input.registry, :custody_slots)
    input = if :ets.member(slots, :boot_initialized), do: restarted_attempt(input), else: input
    owner = self()

    stores =
      Map.new(Keyword.get(input.options, :lifecycle_stores, []), fn store ->
        token = make_ref()
        deadline = store[:original_end]

        original_lanes =
          for worker <- Keyword.get(input.options, :workers, []),
              lifecycle = worker[:lifecycle],
              is_list(lifecycle),
              lifecycle[:store] == store[:id],
              do: Keyword.fetch!(lifecycle, :effect_owner)

        idle? = fn -> Enum.all?(original_lanes, &Effects.available?/1) end

        work = fn ->
          try do
            options = store[:provider_options]

            valid? = fn ->
              now() < deadline and Process.alive?(owner) and Process.alive?(input.runtime) and
                idle?.()
            end

            with true <- valid?.(),
                 true <- Provider.authority?(options),
                 true <- valid?.(),
                 :ok <- apply(store[:provider], :reconcile, [options]),
                 true <- valid?.(),
                 true <- Provider.authority?(options),
                 true <- valid?.() do
              :ok
            else
              _ -> {:error, :reconciliation_admission_closed}
            end
          rescue
            _ -> {:error, :reconciliation_failed}
          catch
            _, _ -> {:error, :reconciliation_failed}
          end
        end

        prior_idle = idle?.()

        admitted =
          now() < deadline and prior_idle and
            Effects.submit(store[:effect_owner], owner, token, work) == :ok

        timer =
          if admitted,
            do: Process.send_after(owner, {:store_deadline, token}, max(0, deadline - now())),
            else: nil

        {store[:id],
         %{
           token: token,
           worker: nil,
           deadline: deadline,
           timer: timer,
           state: if(admitted, do: :pending, else: :blocked),
           reason:
             if(admitted,
               do: nil,
               else:
                 if(prior_idle, do: :old_effect_pending, else: :original_lifecycle_effect_pending)
             ),
           live: admitted,
           expired: not admitted,
           lane: store[:effect_owner],
           original_lanes: original_lanes
         }}
      end)

    state =
      Map.merge(input, %{stores: stores, composition: nil, result: nil, waiter: nil, slots: slots})

    {:ok, state, {:continue, :compose}}
  end

  @impl true
  def handle_continue(:compose, state), do: {:noreply, compose(state)}

  @impl true
  def handle_call({:ready, deadline}, from, %{deadline: deadline} = state) do
    cond do
      state.result != nil -> {:reply, state.result, state}
      state.waiter != nil -> {:reply, {:error, :readiness_pending}, state}
      true -> {:noreply, %{state | waiter: from}}
    end
  end

  def handle_call(:status, _, state) do
    stores =
      Map.new(state.stores, fn {id, entry} ->
        {id,
         Map.take(entry, [:state, :reason, :deadline, :expired, :live])
         |> Map.put(:charged, Effects.pending?(entry.lane))
         |> Map.put(
           :original_lifecycle_pending,
           Enum.count(entry.original_lanes, &(not Effects.available?(&1)))
         )}
      end)

    composition =
      if state.composition,
        do: Map.take(state.composition, [:phase, :live, :expired, :deadline, :resource_pending]),
        else: nil

    {:reply,
     %{
       deadline: state.deadline,
       result: state.result,
       stores: stores,
       effect_capacity: map_size(stores) + 1,
       composition: composition,
       composition_charged: Effects.pending?(state.composition_lane)
     }, state}
  end

  def handle_call({:ready, _}, _, state),
    do: {:reply, {:error, :different_startup_attempt}, state}

  @impl true
  def handle_info({:lifecycle_effect_started, token, worker}, state) do
    if state.composition && state.composition.token == token do
      {:noreply, put_in(state.composition.worker, worker)}
    else
      {:noreply,
       %{
         state
         | stores:
             Map.new(state.stores, fn {id, entry} ->
               {id, if(entry.token == token, do: %{entry | worker: worker}, else: entry)}
             end)
       }}
    end
  end

  def handle_info({:store_deadline, token}, state) do
    stores =
      Map.new(state.stores, fn {id, entry} ->
        {id,
         if(entry.token == token and entry.live,
           do: %{entry | expired: true, state: :blocked, reason: :reconciliation_expired},
           else: entry
         )}
      end)

    {:noreply, compose(%{state | stores: stores})}
  end

  def handle_info({:lifecycle_effect_complete, token, worker, reason, result}, state) do
    if state.composition && state.composition.token == token do
      original = state.composition
      if original.timer, do: Process.cancel_timer(original.timer)
      state = %{state | composition: %{original | live: false}}

      if original.phase == :starting do
        success =
          reason == :normal and original.worker == worker and not original.expired and
            now() < state.deadline and
            match?({:ok, pid} when is_pid(pid), result)

        case result do
          {:ok, child} when is_pid(child) ->
            state =
              put_in(
                state.composition,
                Map.merge(
                  state.composition,
                  %{child: child, monitor: Process.monitor(child), resource_pending: true}
                )
              )

            if success and Process.alive?(child) do
              {:noreply, ready(put_in(state.composition.phase, :running), :ok)}
            else
              {:noreply, retire_composition(ready(state, {:error, :composition_unresolved}))}
            end

          _ ->
            {:noreply, ready(state, {:error, :composition_unresolved})}
        end
      else
        # The cleanup worker has retired. Only its observation of this exact
        # child DOWN releases the tree resource; a timeout/error leaves debt.
        complete = reason == :normal and original.worker == worker and result == :retired
        {:noreply, put_in(state.composition.resource_pending, not complete)}
      end
    else
      stores =
        Map.new(state.stores, fn {id, entry} ->
          if entry.token == token do
            if entry.timer, do: Process.cancel_timer(entry.timer)

            success =
              reason == :normal and entry.worker == worker and result == :ok and not entry.expired and
                now() < entry.deadline and Process.alive?(state.runtime) and
                Enum.all?(entry.original_lanes, &Effects.available?/1)

            if success, do: release_store_guards(state, id)

            {id,
             %{
               entry
               | live: false,
                 state: if(success, do: :ready, else: :blocked),
                 reason: if(success, do: nil, else: entry.reason || :reconciliation_failed)
             }}
          else
            {id, entry}
          end
        end)

      {:noreply, compose(%{state | stores: stores})}
    end
  end

  def handle_info(
        {:composition_deadline, token},
        %{composition: %{token: token} = entry} = state
      ),
      do:
        {:noreply,
         ready(%{state | composition: %{entry | expired: true}}, {:error, :composition_expired})}

  def handle_info(
        {:DOWN, ref, :process, child, reason},
        %{composition: %{monitor: ref, child: child, phase: :running}} = state
      ),
      do: {:stop, {:topology_down, reason}, state}

  def handle_info(
        {:DOWN, ref, :process, child, _},
        %{composition: %{monitor: ref, child: child} = entry} = state
      ),
      do: {:noreply, %{state | composition: %{entry | resource_pending: false}}}

  def handle_info(_, state), do: {:noreply, state}

  defp compose(%{composition: composition} = state) when not is_nil(composition), do: state

  defp compose(state) do
    if Enum.any?(state.stores, fn {_, entry} -> entry.state == :pending end) do
      state
    else
      blocked =
        Map.new(
          Enum.filter(state.stores, fn {_, entry} -> entry.state == :blocked end),
          fn {id, entry} -> {id, entry.reason} end
        )

      Registry.put_meta(state.registry, :custody_quarantine, blocked)

      workers =
        Enum.reject(
          Keyword.get(state.options, :workers, []),
          &Map.has_key?(blocked, get_in(&1, [:lifecycle, :store]))
        )

      token = make_ref()
      owner = self()
      attempt = %{owner: owner, token: token, deadline: state.deadline, runtime: state.runtime}

      options =
        Keyword.merge(state.options,
          workers: workers,
          startup_deadline: state.deadline,
          startup_attempt: attempt
        )

      work = fn ->
        # A temporary tree is removed when this boot owner (or its Registry)
        # restarts. The new boot owner is the sole tree producer. The tree's init
        # revalidates this exact original attempt after the supervisor dequeues
        # the request; an old queued request cannot start after controller loss.
        spec = Supervisor.child_spec({Snakepit.Runtime.Children, options}, restart: :temporary)

        if now() < state.deadline and Process.alive?(owner),
          do: Supervisor.start_child(state.runtime, spec),
          else: {:error, :composition_expired}
      end

      if now() < state.deadline and
           Effects.submit(state.composition_lane, self(), token, work) == :ok do
        timer =
          Process.send_after(
            self(),
            {:composition_deadline, token},
            max(0, state.deadline - now())
          )

        %{
          state
          | composition: %{
              token: token,
              worker: nil,
              timer: timer,
              expired: false,
              live: true,
              phase: :starting,
              deadline: state.deadline,
              resource_pending: false
            }
        }
      else
        ready(state, {:error, :composition_unavailable})
      end
    end
  end

  defp release_store_guards(state, store_id) do
    authority = Keyword.get(state.options, :authority_id, "snakepit")

    for worker <- Keyword.get(state.options, :workers, []),
        get_in(worker, [:lifecycle, :store]) == store_id do
      # Only this immutable configured store's exact failed-start admission
      # guard is released by its timely, actual-DOWN reconciliation result.
      # Other stores, active ownership and bookkeeping remain unchanged.
      :ets.delete_object(state.slots, {{authority, :worker, worker[:id]}, :unresolved})
    end

    :ok
  end

  defp retire_composition(state) do
    original = state.composition
    token = make_ref()
    deadline = now() + 8_000
    runtime = state.runtime
    child = original.child

    work = fn ->
      monitor = Process.monitor(child)
      # No other composition can be admitted while this original lane is held.
      # Verify the exact PID before acting on the supervisor child identifier.
      case List.keyfind(Supervisor.which_children(runtime), Snakepit.Runtime.Children, 0) do
        {Snakepit.Runtime.Children, ^child, _, _} ->
          Supervisor.terminate_child(runtime, Snakepit.Runtime.Children)

        _ ->
          :ok
      end

      receive do
        {:DOWN, ^monitor, :process, ^child, _} -> :retired
      end
    end

    if Effects.submit(state.composition_lane, self(), token, work) == :ok do
      timer = Process.send_after(self(), {:composition_deadline, token}, max(0, deadline - now()))

      %{
        state
        | composition: %{
            original
            | token: token,
              worker: nil,
              timer: timer,
              expired: false,
              live: true,
              phase: :retiring,
              deadline: deadline
          }
      }
    else
      put_in(state.composition.phase, :unresolved)
    end
  end

  defp ready(state, result) do
    original = state.result || result
    if original == :ok, do: :ets.insert(state.slots, {:boot_initialized, true})
    if state.waiter, do: GenServer.reply(state.waiter, original)
    %{state | result: original, waiter: nil}
  end

  defp restarted_attempt(input) do
    started = now()

    stores =
      Enum.map(Keyword.get(input.options, :lifecycle_stores, []), fn store ->
        Keyword.put(store, :original_end, started + Keyword.get(store, :start_timeout, 60_000))
      end)

    options = Keyword.put(input.options, :lifecycle_stores, stores)
    %{input | options: options, deadline: started + Snakepit.Runtime.startup_budget(options)}
  end
end
