defmodule Snakepit.Qualification.Packages.CommandLane do
  @moduledoc false
  use GenServer

  # One fixed generation outlives callers. Losing it permanently fences this
  # VM; no replacement process may forget an original native obligation.
  @generation {__MODULE__, :generation}
  @capacity 32
  @commands 0..27
  @witnesses 28..31

  def ensure_admission!(ending \\ System.monotonic_time(:millisecond) + 1000) do
    {owner, table} = owner!(ending)
    validate_live_callers!(table)
    unless Process.alive?(owner) and :ets.lookup(table, :fence) == [],
      do: raise(ArgumentError, "original native command lane is fenced; retain its original obligations")
    :ok
  rescue
    ArgumentError -> raise ArgumentError, "original native command lane is unavailable or fenced"
  end

  def reserve!(kind, original, ending) when kind in [:command, :witness] do
    true = is_map(original) and byte_size(:erlang.term_to_binary(original)) <= 8192
    true = is_integer(ending) and ending > System.monotonic_time(:millisecond)
    :ok = ensure_admission!(ending)
    {owner, table} = owner!(ending)
    token = make_ref()
    caller = self()
    slots = if kind == :witness, do: @witnesses, else: @commands
    slot = Enum.find(slots, &:ets.insert_new(table, {&1, token, caller, original, ending})) ||
      raise(ArgumentError, "fixed native command capacity is charged")
    lease = %{owner: owner, table: table, slot: slot, token: token, caller: caller, ending: ending}
    retain(lease, original, nil, false, false)
    send(owner, {:reserved, lease})
    :ok = ensure_admission!(ending)
    lease
  end

  def register!(lease), do: request!(lease, {:register, self()}, lease.ending)

  def acquired(lease, os_pid) do
    # Identity is retained independently of the caller before any receipt I/O.
    original = case :persistent_term.get({__MODULE__, :slot, lease.slot}, nil) do
      %{token: token, original: original} when token == lease.token -> original
      _ -> %{}
    end
    retain(lease, original, os_pid, false, false)
    send(lease.owner, {:acquired, lease.token, self(), os_pid})
    :ok
  end

  def completed(lease, retired, evidence) when is_boolean(retired) do
    true = is_map(evidence) and byte_size(:erlang.term_to_binary(evidence)) <= 131_072
    if not retired, do: fence(lease, "native_retirement_unresolved")
    send(lease.owner, {:completed, lease.token, self(), retired, evidence})
    :ok
  end

  def join!(lease, ending), do: request!(lease, {:join, self()}, ending)

  def fence(lease, reason) do
    case :ets.lookup(lease.table, lease.slot) do
      [{slot, token, _, _, _}] when slot == lease.slot and token == lease.token ->
        :ets.insert_new(lease.table, {:fence, String.slice(to_string(reason), 0, 256)})
      _ -> :ok
    end
    :ok
  rescue
    ArgumentError -> :ok # A lost generation is already permanently fenced.
  end

  def halt!(reason) do
    {_, table} = owner!()
    :ets.insert_new(table, {:fence, String.slice(to_string(reason), 0, 256)})
    :ok
  end

  def snapshot do
    marker = :persistent_term.get(@generation, nil)
    obligations = for slot <- 0..(@capacity-1),
      %{original: original, os_pid: pid, native_retired: retired, worker_down: down} <-
        [:persistent_term.get({__MODULE__, :slot, slot}, nil)] do
      Map.merge(original, %{slot: slot, original_os_pid: pid, native_retired: retired, worker_down: down})
    end
    fenced = case marker do
      nil -> false
      %{owner: owner, table: table} ->
        not Process.alive?(owner) or table_fenced?(table)
    end
    %{capacity: @capacity, outstanding: length(obligations), fenced: fenced, obligations: obligations}
  end

  defp request!(lease, request, ending) do
    remaining = ending - System.monotonic_time(:millisecond)
    if remaining <= 0 do
      fence(lease, "original_deadline")
      raise ArgumentError, "native command lane original deadline"
    end
    result = GenServer.call(lease.owner, {request, lease}, remaining)
    if result != :ok or System.monotonic_time(:millisecond) >= ending do
      fence(lease, "unresolved_or_late_owner_join")
      raise ArgumentError, "native command lane could not join original retirement"
    end
    :ok
  catch
    :exit, _ ->
      fence(lease, "lane_call_lost")
      raise ArgumentError, "native command lane lost while preserving original obligation"
  end

  defp owner!(ending \\ System.monotonic_time(:millisecond) + 1000) do
    if System.monotonic_time(:millisecond) >= ending,
      do: raise(ArgumentError, "native command generation initialization deadline")
    case :persistent_term.get(@generation, nil) do
      nil ->
        case GenServer.start(__MODULE__, nil, name: __MODULE__, timeout: max(ending - System.monotonic_time(:millisecond), 1)) do
          {:ok, _} -> owner!(ending)
          {:error, {:already_started, _}} -> owner!(ending)
          _ -> raise ArgumentError, "native command generation unavailable"
        end
      %{owner: owner, table: table} ->
        if Process.alive?(owner), do: {owner, table}, else: raise(ArgumentError, "original native command generation lost")
    end
  end

  @impl true
  def init(nil) do
    if :persistent_term.get(@generation, nil) == nil do
      table = :ets.new(__MODULE__, [:set, :public, {:write_concurrency, true}])
      :persistent_term.put(@generation, %{owner: self(), table: table})
      {:ok, %{table: table, jobs: %{}}}
    else
      {:stop, :original_generation_unresolved}
    end
  end

  @impl true
  def handle_info({:reserved, lease}, state), do: {:noreply, remember(state, lease)}
  def handle_info({:acquired, token, worker, os_pid}, state) do
    case state.jobs[token] do
      %{worker: ^worker} = job ->
        job = %{job | os_pid: os_pid}
        retain(job.lease, job.original, os_pid, job.retired, job.down)
        {:noreply, put_in(state.jobs[token], job)}
      _ -> {:noreply, state}
    end
  end
  def handle_info({:completed, token, worker, retired, evidence}, state) do
    case state.jobs[token] do
      %{worker: ^worker, completed: false} = job ->
        job = %{job | completed: true, retired: retired, evidence: evidence}
        retain(job.lease, job.original, job.os_pid, retired, job.down)
        {:noreply, reconcile(put_in(state.jobs[token], job), token)}
      _ -> {:noreply, state}
    end
  end
  def handle_info({:DOWN, monitor, :process, pid, reason}, state) do
    case Enum.find(state.jobs, fn {_, j} -> j.worker_monitor == monitor and j.worker == pid or j.caller_monitor == monitor and j.lease.caller == pid end) do
      {token, %{worker_monitor: ^monitor} = job} ->
        job = %{job | down: true, down_reason: reason}
        if reason != :normal or not job.retired, do: fence(job.lease, "worker_down_without_native_retirement")
        retain(job.lease, job.original, job.os_pid, job.retired, true)
        {:noreply, reconcile(put_in(state.jobs[token], job), token)}
      {token, job} ->
        if not (job.retired and job.down and job.down_reason == :normal),
          do: fence(job.lease, "caller_down_with_original_obligation")
        {:noreply, reconcile(put_in(state.jobs[token], %{job | caller_down: true}), token)}
      nil -> {:noreply, state}
    end
  end
  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def handle_call({{:register, worker}, lease}, {sender, _}, state) when worker == sender and is_pid(worker) do
    state = remember(state, lease)
    case state.jobs[lease.token] do
      %{worker: nil} = job ->
        if lease.ending > System.monotonic_time(:millisecond) and Process.alive?(lease.caller) and not table_fenced?(state.table) do
          job = %{job | worker: worker, worker_monitor: Process.monitor(worker)}
          {:reply, :ok, put_in(state.jobs[lease.token], job)}
        else
          fence(lease, "late_or_unavailable_registration")
          {:reply, :refused, state}
        end
      _ -> {:reply, :refused, state}
    end
  end
  def handle_call({{:join, caller}, lease}, {sender, _} = from, state) when caller == sender do
    case state.jobs[lease.token] do
      %{lease: %{caller: ^caller}, waiter: nil} = job ->
        state = put_in(state.jobs[lease.token], %{job | waiter: from})
        {:noreply, reconcile(state, lease.token)}
      _ -> {:reply, :refused, state}
    end
  end
  def handle_call(_, _from, state), do: {:reply, :refused, state}

  defp remember(state, lease) do
    case :ets.lookup(state.table, lease.slot) do
      [{slot, token, caller, original, ending}] when slot == lease.slot and token == lease.token and caller == lease.caller and ending == lease.ending ->
        if Map.has_key?(state.jobs, token) do
          state
        else
          job = %{lease: lease, original: original, caller_monitor: Process.monitor(caller),
            caller_down: false, worker: nil, worker_monitor: nil, os_pid: nil,
            completed: false, retired: false, evidence: %{}, down: false, down_reason: nil, waiter: nil}
          put_in(state.jobs[token], job)
        end
      _ -> state
    end
  end

  defp reconcile(state, token) do
    case state.jobs[token] do
      %{retired: true, down: true, down_reason: :normal} = job when job.waiter != nil or job.caller_down ->
        Process.demonitor(job.caller_monitor, [:flush])
        :persistent_term.erase({__MODULE__, :slot, job.lease.slot})
        :ets.delete_object(state.table, {job.lease.slot, token, job.lease.caller, job.original, job.lease.ending})
        if job.waiter, do: GenServer.reply(job.waiter, :ok)
        %{state | jobs: Map.delete(state.jobs, token)}
      %{completed: true, retired: false, waiter: waiter} = job when waiter != nil ->
        GenServer.reply(waiter, :unresolved)
        put_in(state.jobs[token], %{job | waiter: nil})
      %{down: true, waiter: waiter} = job when waiter != nil ->
        GenServer.reply(waiter, :unresolved)
        put_in(state.jobs[token], %{job | waiter: nil})
      _ -> state
    end
  end

  defp retain(lease, original, os_pid, retired, down), do:
    :persistent_term.put({__MODULE__, :slot, lease.slot}, %{token: lease.token, original: original,
      os_pid: os_pid, native_retired: retired, worker_down: down})

  defp validate_live_callers!(table) do
    for {_, _, caller, _, _} <- :ets.tab2list(table), not Process.alive?(caller),
      do: :ets.insert_new(table, {:fence, "unjoined_original_caller_down"})
  end
  defp table_fenced?(table) do
    :ets.lookup(table, :fence) != []
  rescue
    ArgumentError -> true
  end
end
