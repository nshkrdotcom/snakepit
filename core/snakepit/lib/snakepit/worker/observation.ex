defmodule Snakepit.Worker.Observation do
  @moduledoc "Bounded best-effort diagnostics. Observations grant no authority."
  # Each owning shell reserves one fixed callback worker for its lifetime.
  # There is one admitted event and no waiting queue. A slow callback drops
  # further observations; no timeout creates replacement diagnostic capacity.
  @keys [:worker_id, :request_id, :attempt_id, :call_id, :delivery_seq, :session_id,
    :incarnation_id, :knowledge_revision, :execution_status, :result_validity,
    :resource_safety, :delivery_status, :admission, :readiness, :status, :reason]

  alias __MODULE__.Account

  def open(nil), do: nil
  def open(sink) when is_function(sink, 3) do
    case Account.reserve(self(), sink, __MODULE__) do
      nil -> nil
      state -> Map.put(state, :monitor, Process.monitor(state.owner))
    end
  end

  def emit(nil, _, _, _), do: :ok
  def emit(%{owner: owner, gate: gate}, event, measurements, metadata) do
    if valid?(event, measurements, metadata) and :atomics.compare_exchange(gate, 1, 0, 1) == :ok do
      send(owner, {:observation, event, measurements, metadata})
    end
    :ok
  end

  def pending?(nil), do: false
  def pending?(%{gate: gate}), do: :atomics.get(gate, 1) != 0

  def close(nil), do: :ok
  def close(%{owner: owner, monitor: old_monitor}) do
    Process.demonitor(old_monitor, [:flush])
    monitor = Process.monitor(owner)
    send(owner, :close)
    # Actual callback completion and worker DOWN own retirement. This may
    # remain unresolved after the caller has stopped accepting observations.
    receive do {:DOWN, ^monitor, :process, ^owner, _} -> :ok end
  end

  defp valid?(event, measurements, metadata) do
    event?(event) and measurements == %{} and
      is_map(metadata) and not is_struct(metadata) and map_size(metadata) <= length(@keys) and
      Enum.all?(metadata, fn {key, value} -> key in @keys and scalar?(value) end)
  end
  defp event?([:snakepit, a]), do: is_atom(a)
  defp event?([:snakepit, a, b]), do: is_atom(a) and is_atom(b)
  defp event?([:snakepit, a, b, c]), do: is_atom(a) and is_atom(b) and is_atom(c)
  defp event?(_), do: false
  defp scalar?(value) when is_binary(value), do: byte_size(value) <= 256
  defp scalar?(value), do: is_atom(value) or (is_integer(value) and value >= 0 and value <= 18_446_744_073_709_551_615)

  @doc false
  def run(parent, gate, sink), do: loop(parent, Process.monitor(parent), gate, sink)

  defp loop(parent, monitor, gate, sink) do
    receive do
      {:observation, event, measurements, metadata} ->
        try do sink.(event, measurements, metadata)
        rescue _ -> :ok
        catch _, _ -> :ok end
        :atomics.put(gate, 1, 0)
        loop(parent, monitor, gate, sink)
      :close -> :ok
      {:DOWN, ^monitor, :process, ^parent, _} -> :ok
    end
  end

  # Worker and Pool packages share one node-local effect account without a
  # dependency from the neutral Core to either shell. At most 64 callback
  # workers, including retiring or orphaned workers, exist under this account.
  # The table's VM heir preserves every charge if the account itself crashes.
  # A reservation interrupted before its PID was recorded remains fail-closed.
  defmodule Account do
    use GenServer
    @name :snakepit_diagnostic_account
    @table :snakepit_diagnostic_obligations
    @capacity 64

    def reserve(parent, sink, implementation) do
      case GenServer.start(__MODULE__, nil, name: @name) do
        {:ok, pid} -> request(pid, parent, sink, implementation)
        {:error, {:already_started, pid}} -> request(pid, parent, sink, implementation)
        _ -> nil
      end
    end
    defp request(account, parent, sink, implementation) do
      GenServer.call(account, {:reserve, parent, sink, implementation}, 5000)
    catch :exit, _ -> nil end

    @impl true
    def init(nil) do
      if :ets.whereis(@table) == :undefined do
        :ets.new(@table, [:named_table, :public, :set, {:heir, Process.whereis(:init), :diagnostic_obligations}])
        for slot <- 0..(@capacity - 1), do: :ets.insert(@table, {slot, :free})
      end
      monitors = Enum.reduce(:ets.tab2list(@table), %{}, fn
        {slot, reference, pid}, acc when is_pid(pid) -> Map.put(acc, Process.monitor(pid), {slot, reference, pid})
        _, acc -> acc
      end)
      {:ok, monitors}
    end

    @impl true
    def handle_call({:reserve, parent, sink, implementation}, _, monitors) do
      available = Enum.find(:ets.tab2list(@table), &match?({_, :free}, &1))
      if Process.alive?(parent) and available != nil do
        {slot, :free} = available
        reference = make_ref()
        true = :ets.insert(@table, {slot, reference, :reserved})
        gate = :atomics.new(1, signed: false)
        worker = spawn(fn -> implementation.run(parent, gate, sink) end)
        monitor = Process.monitor(worker)
        true = :ets.insert(@table, {slot, reference, worker})
        {:reply, %{owner: worker, gate: gate}, Map.put(monitors, monitor, {slot, reference, worker})}
      else
        {:reply, nil, monitors}
      end
    end
    @impl true
    def handle_info({:DOWN, monitor, :process, pid, _}, monitors) do
      case Map.pop(monitors, monitor) do
        {{slot, reference, ^pid}, remaining} ->
          # Only actual DOWN for the original monitor/PID discharges this cell.
          if :ets.lookup(@table, slot) == [{slot, reference, pid}],
            do: :ets.insert(@table, {slot, :free})
          {:noreply, remaining}
        _ -> {:noreply, monitors}
      end
    end
    def handle_info(_, monitors), do: {:noreply, monitors}
  end

end
