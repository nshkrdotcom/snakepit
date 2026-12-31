defmodule Snakepit.Carrier.Owner do
  @moduledoc false
  # One charged effect owner covers reservation, native PREP, profile reads,
  # one pending frame and physical retirement. It owns no admission policy,
  # custody, application identity or retry permission.
  alias Snakepit.{Bootstrap, Carrier}
  alias __MODULE__.Account
  @maximum 8_388_612
  defp now, do: System.monotonic_time(:millisecond)

  def start(channel, context, token) do
    parent = self()
    if now() < context.deadline do
      gate = :atomics.new(1, signed: false)
      case Account.reserve(fn -> reserve(parent, channel, context, token, gate) end) do
        {:ok, pid} ->
          %{owner: pid, monitor: Process.monitor(pid), ref: token, gate: gate,
            bound: false, deadline: context.deadline}
        :full -> {:error, :carrier_capacity}
      end
    else
      {:error, :startup_expired}
    end
  end

  def bind(%{bound: false} = state, token, facts) do
    send(state.owner, {:bind, state.ref, token, facts})
    %{state | bound: true}
  end

  def send_frame(state, frame) when is_binary(frame) and byte_size(frame) in 1..@maximum do
    cond do
      not state.bound or now() >= state.deadline or not Process.alive?(state.owner) -> {:lost, state}
      :atomics.compare_exchange(state.gate, 1, 0, 1) != :ok -> {:busy, state}
      true ->
        send(state.owner, {:send, state.ref, frame, state.deadline})
        {:accepted, state}
    end
  end
  def send_frame(state, _), do: {:lost, state}

  def close(state), do: send(state.owner, {:close, state.ref})
  def handle(state), do: state.owner
  def handle_info(_, _), do: :unmatched

  defp reserve(parent, channel, context, token, gate) do
    # Native Ports may report link failure before their terminal OS evidence.
    # Keep this actor alive to consume the original adapter's retirement event.
    Process.flag(:trap_exit, true)
    parent_monitor = Process.monitor(parent)
    result = if now() < context.deadline and Process.alive?(parent),
      do: Carrier.open(channel, context), else: {:error, :startup_expired}
    case result do
      {:ok, module, state, {:inherited_bootstrap, fields}} when is_map(fields) ->
        Process.put({__MODULE__, :adapter_state}, state)
        try do
          if now() < context.deadline and Process.alive?(parent) do
            bootstrap = Bootstrap.encode(context.client_id, context.launch_secret, fields)
            send(parent, {:carrier_prepared, token, self(), {:ok, bootstrap}})
            loop(parent, parent_monitor, token, gate, module, state)
          else
            send(parent, {:carrier_prepared, token, self(), {:error, :startup_expired}})
          end
        after
          # A blocking close remains this same charged owner. The concrete
          # adapters wait for actual helper/socket-owner retirement.
          module.close(Process.delete({__MODULE__, :adapter_state}))
        end
      _ ->
        send(parent, {:carrier_prepared, token, self(), {:error, :carrier_preparation_failed}})
    end
  end

  defp loop(parent, monitor, ref, gate, module, state) do
    # The effect boundary retains the latest successfully returned handle set.
    # An exception may stop progress; it never restores a superseded handle.
    Process.put({__MODULE__, :adapter_state}, state)
    receive do
      {:bind, ^ref, token, facts} ->
        case module.bind(state, facts) do
          {:ok, next, _} ->
            send(parent, {:carrier_bound, ref, self(), token, :ok})
            loop(parent, monitor, ref, gate, module, next)
          _ -> send(parent, {:carrier_bound, ref, self(), token, :error})
        end
      {:send, ^ref, frame, deadline} ->
        case module.send_frame(Carrier.deadline(state, deadline), frame) do
          {:accepted, next} -> loop(parent, monitor, ref, gate, module, next)
          {_, next} ->
            Process.put({__MODULE__, :adapter_state}, next)
            send(parent, {:carrier_lost, ref, self()})
          _ -> send(parent, {:carrier_lost, ref, self()})
        end
      {:close, ^ref} -> :ok
      {:DOWN, ^monitor, :process, ^parent, _} -> :ok
      message ->
        case module.handle_info(state, message) do
          {:frame, bytes, next} when is_binary(bytes) and byte_size(bytes) <= @maximum ->
            :atomics.put(gate, 1, 0)
            send(parent, {:carrier_frame, ref, self(), bytes})
            loop(parent, monitor, ref, gate, module, next)
          {:noop, next} -> loop(parent, monitor, ref, gate, module, next)
          {:lost, next} ->
            Process.put({__MODULE__, :adapter_state}, next)
            send(parent, {:carrier_lost, ref, self()})
          :unmatched -> loop(parent, monitor, ref, gate, module, state)
          _ -> send(parent, {:carrier_lost, ref, self()})
        end
    end
  end
  # The shell's monitor is not the installation-wide account. A forced Guest
  # exit can leave open/bind/close blocked in the original effect actor. These
  # 64 fixed VM cells remain charged across both shell and account restarts.
  defmodule Account do
    use GenServer
    @name :snakepit_carrier_account
    @table :snakepit_carrier_obligations
    @capacity 64

    def reserve(effect) when is_function(effect, 0) do
      case ensure_account() do
        :ok -> reserve_cell(effect, 0)
        :unavailable -> :full
      end
    rescue
      # A concurrent first start can observe the registered account before
      # its fixed table is initialized. Refusal creates no effect actor.
      ArgumentError -> :full
    end

    defp ensure_account do
      case GenServer.start(__MODULE__, nil, name: @name) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
        _ -> :unavailable
      end
    end

    defp reserve_cell(_, @capacity), do: :full
    defp reserve_cell(effect, slot) do
      reference = make_ref()
      # No carrier callback, filesystem read or native operation runs in this
      # reservation path. One atomic bounded cell is charged before spawn.
      selected = :ets.select_replace(@table,
        [{{slot, :free}, [], [{:const, {slot, reference, :reserved}}]}])
      if selected == 1 do
        pid = spawn(effect)
        true = :ets.insert(@table, {slot, reference, pid})
        # A crash before the PID update leaves a fail-closed reservation, never
        # reusable capacity. A later account start observes every recorded PID.
        if account = Process.whereis(@name),
          do: send(account, {:observe, slot, reference, pid})
        {:ok, pid}
      else
        reserve_cell(effect, slot + 1)
      end
    end

    @impl true
    def init(nil) do
      if :ets.whereis(@table) == :undefined do
        :ets.new(@table, [:named_table, :public, :set,
          {:heir, Process.whereis(:init), :carrier_obligations}])
        for slot <- 0..(@capacity - 1), do: :ets.insert(@table, {slot, :free})
      end
      monitors = Enum.reduce(0..(@capacity - 1), %{}, fn slot, acc ->
        case :ets.lookup(@table, slot) do
          [{^slot, reference, pid}] when is_pid(pid) ->
            Map.put(acc, Process.monitor(pid), {slot, reference, pid})
          _ -> acc
        end
      end)
      {:ok, monitors}
    end

    @impl true
    def handle_info({:observe, slot, reference, pid}, monitors) do
      entry = {slot, reference, pid}
      tracked = Enum.any?(monitors, fn {_, original} -> original == entry end)
      if not tracked and :ets.lookup(@table, slot) == [entry],
        do: {:noreply, Map.put(monitors, Process.monitor(pid), entry)},
        else: {:noreply, monitors}
    end
    def handle_info({:DOWN, monitor, :process, pid, _}, monitors) do
      case Map.pop(monitors, monitor) do
        {{slot, reference, ^pid}, remaining} ->
          if :ets.lookup(@table, slot) == [{slot, reference, pid}],
            do: :ets.insert(@table, {slot, :free})
          {:noreply, remaining}
        _ -> {:noreply, monitors}
      end
    end
    def handle_info(_, monitors), do: {:noreply, monitors}
  end

end
