defmodule Snakepit.Pool do
  @moduledoc """
  Optional bounded scheduler over Core targets. Start independently with `workers:` and `executor:`.
  It owns its queue, task reservations and their timers. Endpoints own execution and resources.
  Caller identity is forwarded explicitly through tasks; it is never encoded in a Request.
  """
  use GenServer
  @behaviour Snakepit.Core.Service
  alias Snakepit.Pool.Observation
  alias Snakepit.Core.{Eligibility, Error, Executor, Outcome, Publication, Request, Scope}
  alias Snakepit.Pool.Model

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))
  def child_spec(opts), do: %{id: Keyword.get(opts, :id, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  @impl Snakepit.Core.Service
  def invoke(server, request, opts \\ []), do: call(server, {:invoke, request}, opts)
  @impl Snakepit.Core.Service
  def open_scope(server, owner_id, opts \\ []), do: call(server, {:open_scope, owner_id}, opts)
  @impl Snakepit.Core.Service
  def close_scope(server, scope, opts \\ []), do: call(server, {:close_scope, scope}, opts)
  @impl Snakepit.Core.Service
  def release(server, scope, handles, opts \\ []), do: call(server, {:release, scope, handles}, opts)
  def exclude_member(server, target), do: GenServer.call(server, {:exclude_member, target})
  def status(server), do: GenServer.call(server, :status)

  defp call(server, command, opts) do
    caller = Keyword.get(opts, :caller, self())
    GenServer.call(server, {:submit, command, Keyword.put(opts, :caller, caller), System.monotonic_time(:millisecond)}, :infinity)
    |> receive_publication()
  end

  defp receive_publication(%Publication{owner: owner, result: result, confirm: confirm}) when owner == self(), do: confirm.(result)
  defp receive_publication(result), do: result

  @impl true
  def init(opts) do
    # This private supervisor is linked to the coordinator. Loss of the coordinator cancels
    # only its local dispatch tasks. Endpoint timers and original-owner monitors remain authoritative.
    executor = Keyword.fetch!(opts, :executor)
    unless is_atom(executor) and Code.ensure_loaded?(executor) and Executor.check(executor.module_info(:exports), :invoke) == :ok,
      do: raise(ArgumentError, "pool executor must implement invoke/3")
    observe? = Executor.check(executor.module_info(:exports), :eligibility) == :ok
    keys = [:id, :name, :workers, :executor, :executor_options, :max_active, :max_queue, :policy, :telemetry_sink]
    unless Keyword.keyword?(opts) and Enum.uniq(Keyword.keys(opts)) == Keyword.keys(opts) and
           Enum.all?(Keyword.keys(opts), &(&1 in keys)) and is_atom(executor) and executor not in [nil, true, false] and
           Keyword.keyword?(Keyword.get(opts, :executor_options, [])), do: raise(ArgumentError, "invalid pool configuration")
    model = Model.new(Keyword.fetch!(opts, :workers), Keyword.put(opts, :observe?, observe?))
    {:ok, tasks} = Task.Supervisor.start_link()
    state = %{model: model,
      executor: executor, executor_options: Keyword.get(opts, :executor_options, []),
      telemetry_sink: Keyword.get(opts, :telemetry_sink), subscriptions: %{}, resubscribe_timer: nil, tasks: tasks, jobs: %{}, task_refs: %{}}
    {:ok, state, {:continue, :subscribe}}
  end

  @impl true
  def handle_continue(:subscribe, state), do: {:noreply, subscribe_missing(state)}

  defp subscribe_missing(%{model: %{observe?: false}} = state), do: state
  defp subscribe_missing(state) do
    next = Enum.reduce(state.model.workers, state, fn target, acc ->
      key = Model.key(target)
      if Map.has_key?(acc.subscriptions, key) do
        acc
      else
        case acc.executor.subscribe(target, self(), acc.executor_options) do
          {:ok, token, pid, %Eligibility{} = snapshot} when is_pid(pid) and is_reference(token) ->
            if {snapshot.authority_id, snapshot.worker_id} != Model.identity(target) do
              if function_exported?(acc.executor, :unsubscribe, 3), do: acc.executor.unsubscribe(target, token, acc.executor_options)
              acc
            else
            %{acc | subscriptions: Map.put(acc.subscriptions, key, %{token: token, monitor: Process.monitor(pid), target: target}),
              model: Model.update_eligibility(acc.model, target, snapshot)}
            end
          _ -> acc
        end
      end
    end)
    next = if map_size(next.subscriptions) < length(next.model.workers), do: schedule_resubscribe(next), else: next
    dispatch_ready(next)
  end

  @impl true
  def handle_call({:exclude_member, target}, _, state) do
    if target in state.model.workers do
      {:reply, :ok, dispatch_ready(%{state | model: Model.exclude_member(state.model, target)})}
    else
      {:reply, {:error, Error.new(:target_unavailable)}, state}
    end
  end
  def handle_call(:status, _, state) do
    {:reply, %{active: map_size(state.model.active), queued: length(state.model.queue),
      max_active: state.model.max_active, max_queue: state.model.max_queue}, state}
  end

  def handle_call({:submit, command, opts, submitted}, from, state) do
    request = request(command, opts)
    with :ok <- Request.validate(request),
         :ok <- Executor.admit_shape(state.executor.module_info(:exports), request),
         true <- request.budget_ms <= 86_400_000 do
      remaining = request.budget_ms - max(0, System.monotonic_time(:millisecond) - submitted)
      if remaining > 0 do
        admit(command, %{request | budget_ms: remaining}, opts, from, state)
      else
        {:reply, rejection(command, request, Error.new(:deadline)), state}
      end
    else
      {:error, error} -> {:reply, rejection(command, request, error), state}
      false -> {:reply, rejection(command, request, Error.new(:budget_limit)), state}
    end
  end

  defp admit(command, request, opts, from, state) do
    id = make_ref()
    case Model.offer(state.model, id, request.scope, {request.requirements, request.operation.namespace}) do
      {:error, code, _} -> {:reply, rejection(command, request, Error.new(code)), state}
      selection ->
        {:ok, model, target} = case selection do
          {:dispatch, model, target} -> {:ok, model, target}
          {:queued, model} -> {:ok, model, nil}
        end
        caller = Keyword.fetch!(opts, :caller)
        job = %{command: command, request: request, opts: opts, from: from,
          owner: Process.monitor(caller), timer: Process.send_after(self(), {:deadline, id}, request.budget_ms),
          deadline: System.monotonic_time(:millisecond) + request.budget_ms, task: nil, target: nil, tried: MapSet.new()}
        next = %{state | model: model, jobs: Map.put(state.jobs, id, job)}
        {:noreply, if(is_nil(target), do: next, else: dispatch(next, id, target))}
    end
  end

  defp dispatch(state, id, target) do
    job = Map.fetch!(state.jobs, id)
    executor = state.executor
    local_options = state.executor_options
    task = Task.Supervisor.async_nolink(state.tasks, fn ->
      remaining = max(0, job.deadline - System.monotonic_time(:millisecond))
      if remaining == 0 do
        rejection(job.command, job.request, Error.new(:deadline))
      else
        opts = Keyword.merge(job.opts, Keyword.delete(local_options, :result_check)) |> Keyword.put(:budget_ms, remaining) |> Keyword.put(:trace, job.request.trace)
          |> Keyword.put(:request_id, job.request.request_id) |> Keyword.put(:attempt_id, job.request.attempt_id)
        case job.command do
          {:invoke, _request} -> executor.invoke(target, %{job.request | budget_ms: remaining}, opts)
          {:open_scope, owner_id} -> executor.open_scope(target, owner_id, opts)
          {:close_scope, scope} -> executor.close_scope(target, scope, opts)
          {:release, scope, handles} -> executor.release(target, scope, handles, opts)
        end
      end
    end)
    %{state | jobs: Map.put(state.jobs, id, %{job | task: task, target: target, tried: MapSet.put(job.tried, Model.key(target))}),
      task_refs: Map.put(state.task_refs, task.ref, id)}
  end

  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    case Map.fetch(state.task_refs, ref) do
      {:ok, id} ->
        job = Map.fetch!(state.jobs, id)
        Process.demonitor(ref, [:flush])
        result = validate_result(job, result)
        {:noreply, maybe_reselect(state, id, result)}
      :error -> {:noreply, state}
    end
  end

  def handle_info({:snakepit_eligibility, token, %Eligibility{} = snapshot}, state) do
    case Enum.find_value(state.subscriptions, fn {_key, sub} -> if sub.token == token, do: sub.target end) do
      nil -> {:noreply, state}
      target ->
        old = Map.get(state.model.eligibility, Model.key(target))
        valid = {snapshot.authority_id, snapshot.worker_id} == Model.identity(target) and
          (is_nil(old) or (snapshot.observed_seq > old.observed_seq))
        if valid, do: {:noreply, dispatch_ready(%{state | model: Model.update_eligibility(state.model, target, snapshot)})},
          else: {:noreply, state}
    end
  end
  def handle_info(:resubscribe, state), do: {:noreply, subscribe_missing(%{state | resubscribe_timer: nil})}
  def handle_info({:deadline, id}, state) do
    case Map.fetch(state.jobs, id) do
      {:ok, job} ->
        result = if job.task,
          do: uncertainty(job.command, job.request, :deadline),
          else: rejection(job.command, job.request, Error.new(:deadline))
        {:noreply, finish(state, id, result)}
      :error -> {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.fetch(state.task_refs, ref) do
      {:ok, id} ->
        job = Map.fetch!(state.jobs, id)
        {:noreply, finish(state, id, uncertainty(job.command, job.request, :executor_lost))}
      :error ->
        state = case Enum.find(state.subscriptions, fn {_key, sub} -> sub.monitor == ref end) do
          {key, sub} ->
            schedule_resubscribe(%{state | subscriptions: Map.delete(state.subscriptions, key), model: Model.update_eligibility(state.model, sub.target, nil)})
          nil -> state
        end
        ids = for {id, job} <- state.jobs, job.owner == ref, do: id
        next = Enum.reduce(ids, state, fn id, acc -> finish(acc, id, :owner_gone) end)
        {:noreply, next}
    end
  end
  def handle_info(_, state), do: {:noreply, state}

  defp schedule_resubscribe(%{resubscribe_timer: nil} = state),
    do: %{state | resubscribe_timer: Process.send_after(self(), :resubscribe, 500)}
  defp schedule_resubscribe(state), do: state

  defp dispatch_ready(state) do
    {model, dispatches} = Model.refresh(state.model)
    Enum.reduce(dispatches, %{state | model: model}, fn {id, target}, acc -> dispatch(acc, id, target) end)
  end

  defp maybe_reselect(state, id, %Outcome{status: :rejected, error: %{code: code}} = result) do
    job = Map.fetch!(state.jobs, id)
    if Outcome.valid_for?(result, job.request) and match?({:invoke, _}, job.command) and is_nil(job.request.scope) and
         to_string(code) in ~w(busy worker_busy draining quarantined target_unavailable session_lost capability_unsupported requirements_unsatisfied) and
         job.deadline > System.monotonic_time(:millisecond) and Process.alive?(Keyword.fetch!(job.opts, :caller)) do
      case Model.reselect(state.model, id, {job.request.requirements, job.request.operation.namespace}, job.tried) do
        {:ok, model, target} ->
          next = %{state | model: model, task_refs: Map.delete(state.task_refs, job.task.ref)}
          dispatch(next, id, target)
        :busy -> finish(state, id, result)
      end
    else
      finish(state, id, result)
    end
  end
  defp maybe_reselect(state, id, result), do: finish(state, id, result)

  defp finish(state, id, result) do
    {job, jobs} = Map.pop(state.jobs, id)
    Process.cancel_timer(job.timer)
    Process.demonitor(job.owner, [:flush])
    if job.task do
      Process.exit(job.task.pid, :kill)
      Process.demonitor(job.task.ref, [:flush])
    end
    # The resource owner can differ from the process awaiting this reply. A live
    # forwarder must settle even when its original owner disappeared.
    result = if result == :owner_gone do
      if job.task, do: uncertainty(job.command, job.request, :caller_down),
        else: rejection(job.command, job.request, Error.new(:caller_down))
    else
      result
    end
    Observation.emit(state.telemetry_sink, [:snakepit, :pool, :settlement], %{}, %{request_id: job.request.request_id})
    GenServer.reply(job.from, result)
    refs = if job.task, do: Map.delete(state.task_refs, job.task.ref), else: state.task_refs
    {model, dispatches} = Model.finish(state.model, id)
    next = %{state | jobs: jobs, task_refs: refs, model: model}
    Enum.reduce(dispatches, next, fn {key, target}, acc -> dispatch(acc, key, target) end)
  end

  defp validate_result(job, %Publication{owner: owner, result: result} = publication) do
    if owner == Keyword.fetch!(job.opts, :caller) and validate_result(job, result) == result,
      do: publication, else: uncertainty(job.command, job.request, :invalid_publication)
  end

  defp validate_result(%{command: {:open_scope, owner_id}, target: target} = job, {:ok, %Scope{} = scope} = result) do
    if Scope.validate(scope) == :ok and scope.owner_id == owner_id and
         {scope.authority_id, scope.domain_id} == Model.identity(target),
      do: result, else: uncertainty(job.command, job.request, :invalid_scope)
  end
  defp validate_result(%{command: {:open_scope, _}}, {:error, %Error{}} = result), do: result
  defp validate_result(%{command: {:open_scope, _}} = job, _),
    do: uncertainty(job.command, job.request, :invalid_scope)
  defp validate_result(job, %Outcome{} = result) do
    if Outcome.valid_for?(result, job.request), do: result,
      else: uncertainty(job.command, job.request, :invalid_settlement)
  end
  defp validate_result(job, _), do: uncertainty(job.command, job.request, :invalid_settlement)

  defp rejection({:open_scope, _}, _, error), do: {:error, error}
  defp rejection(_, request, error), do: Outcome.rejected(request, error)
  defp uncertainty({:open_scope, _}, request, code), do: {:error,
    Error.new(:scope_open_unknown, "scope creation may have completed", %{
      "cause" => to_string(code), "request_id" => request.request_id,
      "attempt_id" => request.attempt_id, "trace_id" => request.trace.trace_id})}
  defp uncertainty(_, request, code), do: Outcome.unknown(request, code)

  defp request({:invoke, request}, _), do: request
  defp request(command, opts) do
    scope = case command do
      {:open_scope, _} -> nil
      {:close_scope, scope} -> scope
      {:release, scope, _} -> scope
    end
    Request.resource(command |> elem(0) |> Atom.to_string(), scope, %{}, resource_ids(opts))
  end

  @impl true
  def terminate(_, state) do
    if Process.alive?(state.tasks), do: Supervisor.stop(state.tasks)
    :ok
  end
  defp resource_ids(opts) do
    opts
    |> Keyword.put_new_lazy(:request_id, &id/0)
    |> Keyword.put_new_lazy(:attempt_id, &id/0)
    |> Keyword.put_new_lazy(:trace, fn -> %Snakepit.Core.Trace{trace_id: id(), span_id: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)} end)
  end

  defp id, do: :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)

end
