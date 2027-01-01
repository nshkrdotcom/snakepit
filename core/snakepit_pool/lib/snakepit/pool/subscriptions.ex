defmodule Snakepit.Pool.Subscriptions do
  @moduledoc false
  use GenServer
  alias Snakepit.Core.{Eligibility, Error}
  alias Snakepit.Pool.Model
  @setup_ms 5_000
  @cleanup_ms 5_000
  @enforce_keys [:pid, :key, :counts, :capacity]
  defstruct [:pid, :key, :counts, :capacity, :configuration]

  # The stable child-spec creator retains this lane across Pool restarts.
  # One original callback/subscription obligation occupies each target slot.
  # There is no task queue and no replacement while that slot is unresolved.
  def prepare(targets, executor, options) do
    key = make_ref()
    counts = :atomics.new(4, signed: false)

    {:ok, pid} =
      GenServer.start(__MODULE__, {self(), key, counts, targets, executor, options},
        timeout: @setup_ms
      )

    %__MODULE__{
      pid: pid,
      key: key,
      counts: counts,
      capacity: length(targets),
      configuration: {targets, executor, options}
    }
  end

  def matches?(%__MODULE__{configuration: configuration}, targets, executor, options),
    do: configuration == {targets, executor, options}

  def matches?(_, _, _, _), do: false

  def bind(nil), do: nil

  def bind(%__MODULE__{} = lane) do
    binding = make_ref()
    send(lane.pid, {:bind, lane.key, self(), binding})
    binding
  end

  def request(nil, _, _), do: :ok

  def request(%__MODULE__{} = lane, binding, target) do
    send(lane.pid, {:subscribe, lane.key, self(), binding, target, now() + @setup_ms})
    :ok
  end

  def release(%__MODULE__{} = lane, binding, target, token) do
    send(lane.pid, {:release, lane.key, self(), binding, target, token})
    :ok
  end

  def retire(nil), do: :ok

  def retire(%__MODULE__{} = lane) do
    send(lane.pid, {:retire, lane.key})
    :ok
  end

  def snapshot(nil),
    do: %{capacity: 0, workers: 0, active: 0, pending: 0, retained: 0, owner_live: false}

  def snapshot(%__MODULE__{} = lane),
    do: %{
      capacity: lane.capacity,
      workers: :atomics.get(lane.counts, 1),
      active: :atomics.get(lane.counts, 2),
      pending: :atomics.get(lane.counts, 3),
      retained: :atomics.get(lane.counts, 4),
      owner_live: Process.alive?(lane.pid)
    }

  @impl true
  def init({creator, key, counts, targets, executor, options}) do
    {:ok,
     %{
       creator: Process.monitor(creator),
       key: key,
       counts: counts,
       targets: Map.new(targets, &{Model.key(&1), &1}),
       executor: executor,
       options: options,
       current: nil,
       rows: %{},
       stopping: false
     }}
  end

  @impl true
  def handle_info({:bind, key, pool, binding}, %{key: key, stopping: false} = state)
      when is_pid(pool) and is_reference(binding) do
    case state.current do
      nil ->
        noreply(%{state | current: {pool, Process.monitor(pool), binding}})

      {old, _monitor, _} when old == pool ->
        send(pool, {:pool_subscription_owner, key, binding, :already_bound})
        noreply(state)

      {old, monitor, _} ->
        if Process.alive?(old) do
          send(pool, {:pool_subscription_owner, key, binding, :original_owner_live})
          noreply(state)
        else
          Process.demonitor(monitor, [:flush])
          next = retire_rows(state)
          noreply(%{next | current: {pool, Process.monitor(pool), binding}})
        end
    end
  end

  def handle_info(
        {:subscribe, key, pool, binding, target, deadline},
        %{key: key, current: {pool, _, binding}, stopping: false} = state
      ) do
    target_key = Model.key(target)

    cond do
      state.targets[target_key] != target or not is_integer(deadline) or deadline <= now() ->
        noreply(state)

      Map.has_key?(state.rows, target_key) ->
        noreply(state)

      true ->
        row = %{
          target: target,
          pool: pool,
          binding: binding,
          phase: :starting,
          worker: nil,
          job: nil,
          result: nil,
          deadline: deadline,
          timer: nil,
          token: nil,
          remote: nil,
          remote_monitor: nil,
          remote_down: false,
          expired: false,
          timeout_observed: false
        }

        noreply(start_job(state, target_key, row, :subscribe, deadline))
    end
  end

  def handle_info({:release, key, pool, binding, target, token}, %{key: key} = state) do
    target_key = Model.key(target)

    case state.rows[target_key] do
      %{pool: ^pool, binding: ^binding, token: ^token, phase: :active} = row ->
        noreply(
          start_job(state, target_key, %{row | expired: true}, :unsubscribe, now() + @cleanup_ms)
        )

      _ ->
        noreply(state)
    end
  end

  def handle_info({:subscription_result, job, result}, state) do
    case find_job(state, job) do
      nil -> noreply(state)
      {key, row} -> noreply(put_in(state.rows[key], %{row | result: result}))
    end
  end

  def handle_info({:subscription_expired, key, job}, state) do
    case state.rows[key] do
      %{job: ^job} = row ->
        notify(state, row, {:pending, :expired})
        # A deadline changes admission, never actual worker ownership.
        noreply(
          put_in(state.rows[key], %{row | expired: true, phase: :retiring, timeout_observed: true})
        )

      _ ->
        noreply(state)
    end
  end

  def handle_info({:DOWN, monitor, :process, _, _}, %{creator: monitor} = state),
    do: noreply(%{retire_rows(state) | current: nil, stopping: true})

  def handle_info({:DOWN, monitor, :process, _, _}, %{current: {_, monitor, _}} = state),
    do: noreply(%{retire_rows(state) | current: nil})

  def handle_info({:DOWN, monitor, :process, _, reason}, state) do
    case find_job(state, monitor) do
      {key, row} ->
        if row.timer, do: Process.cancel_timer(row.timer)
        finished = %{row | worker: nil, job: nil, timer: nil}
        noreply(finish_job(state, key, finished, reason))

      nil ->
        case Enum.find(state.rows, fn {_, row} -> row.remote_monitor == monitor end) do
          {key, row} when reason != :noconnection ->
            next = put_in(state.rows[key], %{row | remote_down: true})
            # This retires only the original BEAM observation endpoint, never
            # its foreign/native custody. A running callback still owns its slot.
            noreply(if is_nil(row.worker), do: release_row(next, key, row), else: next)

          _ ->
            noreply(state)
        end
    end
  end

  def handle_info({:retire, key}, %{key: key} = state),
    do: noreply(%{retire_rows(state) | current: nil, stopping: true})

  def handle_info(_, state), do: noreply(state)

  defp start_job(state, key, row, operation, deadline) do
    parent = self()
    tag = make_ref()
    executor = state.executor
    options = state.options

    {worker, monitor} =
      spawn_monitor(fn ->
        result =
          if now() >= deadline or (operation == :subscribe and not Process.alive?(row.pool)) do
            {:no_effect, :expired}
          else
            try do
              case operation do
                :subscribe ->
                  normalize(executor.subscribe(row.target, row.pool, options))

                :unsubscribe ->
                  if executor.unsubscribe(
                       row.target,
                       row.token,
                       Keyword.put(options, :observation_peer, row.remote)
                     ) == :ok, do: :retired, else: :unresolved
              end
            catch
              _, _ -> :unresolved
            end
          end

        send(parent, {:subscription_result, tag, result})
      end)

    row =
      %{
        row
        | phase: if(operation == :subscribe, do: :starting, else: :retiring),
          worker: worker,
          job: monitor,
          result: nil,
          deadline: deadline,
          timeout_observed: false,
          timer:
            Process.send_after(
              self(),
              {:subscription_expired, key, monitor},
              max(0, deadline - now())
            )
      }
      |> Map.put(:result_tag, tag)
      |> Map.put(:operation, operation)

    put_in(state.rows[key], row)
  end

  defp find_job(state, ref),
    do:
      Enum.find(state.rows, fn {_, row} ->
        row.job == ref or Map.get(row, :result_tag) == ref
      end)

  defp normalize({:ok, token, pid, %Eligibility{} = snapshot})
       when is_reference(token) and is_pid(pid) do
    if :erlang.external_size(snapshot) <= 32_768,
      do: {:ok, token, pid, snapshot},
      else: {:invalid, token, pid}
  end

  defp normalize({:ok, token, pid, _}) when is_reference(token) and is_pid(pid),
    do: {:invalid, token, pid}

  defp normalize({:error, %Error{details: %{"observation" => "not_started"}}}),
    do: {:no_effect, :refused}

  defp normalize(_), do: :unresolved

  defp finish_job(state, key, row, :normal) do
    cond do
      row.remote_down ->
        release_row(state, key, row)

      row.result == :retired ->
        release_row(state, key, row)

      match?({:no_effect, _}, row.result) and row.operation == :subscribe ->
        release_row(state, key, row)

      match?({:ok, _, _, %Eligibility{}}, row.result) ->
        {:ok, token, pid, snapshot} = row.result

        row = %{
          row
          | token: token,
            remote: pid,
            remote_monitor: Process.monitor(pid),
            result: nil
        }

        valid =
          not row.expired and now() < row.deadline and Process.alive?(row.pool) and
            current?(state, row) and
            {snapshot.authority_id, snapshot.worker_id} == Model.identity(row.target)

        if valid do
          row = %{row | phase: :active}
          notify(state, row, {:ready, token, pid, snapshot, row.deadline})
          put_in(state.rows[key], row)
        else
          start_job(state, key, %{row | expired: true}, :unsubscribe, now() + @cleanup_ms)
        end

      match?({:invalid, _, _}, row.result) ->
        {:invalid, token, pid} = row.result

        row = %{
          row
          | token: token,
            remote: pid,
            remote_monitor: Process.monitor(pid),
            result: nil,
            expired: true
        }

        start_job(state, key, row, :unsubscribe, now() + @cleanup_ms)

      true ->
        notify(state, row, {:pending, :unresolved})
        put_in(state.rows[key], %{row | phase: :unresolved, result: nil})
    end
  end

  defp finish_job(state, key, row, _) do
    notify(state, row, {:pending, :worker_failed})
    put_in(state.rows[key], %{row | phase: :unresolved, result: nil})
  end

  defp retire_rows(state) do
    Enum.reduce(state.rows, state, fn {key, row}, acc ->
      case row do
        %{phase: :active, worker: nil} ->
          start_job(acc, key, %{row | expired: true}, :unsubscribe, now() + @cleanup_ms)

        _ ->
          put_in(acc.rows[key], %{row | expired: true})
      end
    end)
  end

  defp release_row(state, key, row) do
    if row.remote_monitor, do: Process.demonitor(row.remote_monitor, [:flush])
    # The new Pool may already be waiting for the same target slot. Retirement
    # of the old generation makes the slot available; it publishes no old facts.
    case state.current do
      {pool, _, binding} ->
        send(pool, {:pool_subscription, state.key, binding, row.target, :released})

      nil ->
        :ok
    end

    %{state | rows: Map.delete(state.rows, key)}
  end

  defp current?(%{current: {pool, _, binding}}, %{pool: pool, binding: binding}), do: true
  defp current?(_, _), do: false

  defp notify(state, row, event) do
    if current?(state, row),
      do:
        send(
          row.pool,
          {:pool_subscription, state.key, row.binding, row.target, event}
        )
  end

  defp noreply(state) do
    rows = Map.values(state.rows)
    :atomics.put(state.counts, 1, Enum.count(rows, &is_pid(&1.worker)))
    :atomics.put(state.counts, 2, Enum.count(rows, &(&1.phase == :active)))
    :atomics.put(state.counts, 3, Enum.count(rows, &(&1.phase == :starting)))
    :atomics.put(state.counts, 4, Enum.count(rows, &(&1.phase in [:retiring, :unresolved])))
    if state.stopping and rows == [], do: {:stop, :normal, state}, else: {:noreply, state}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
