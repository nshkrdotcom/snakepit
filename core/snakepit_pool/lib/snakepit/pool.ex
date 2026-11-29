defmodule Snakepit.Pool do
  @moduledoc """
  Optional bounded scheduler over Core targets. Start independently with `workers:` and `executor:`.
  It owns its queue, task reservations and their timers. Endpoints own execution and resources.
  Caller identity is forwarded explicitly through tasks; it is never encoded in a Request.
  """
  use GenServer
  @behaviour Snakepit.Core.Service
  alias Snakepit.Core.{Error, Operation, Outcome, Request, Scope, Trace}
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
  def status(server), do: GenServer.call(server, :status)

  defp call(server, command, opts) do
    caller = Keyword.get(opts, :caller, self())
    GenServer.call(server, {:submit, command, Keyword.put(opts, :caller, caller), System.monotonic_time(:millisecond)}, :infinity)
  end

  @impl true
  def init(opts) do
    # This private supervisor is linked to the coordinator. Loss of the coordinator cancels
    # only its local dispatch tasks. Endpoint timers and original-owner monitors remain authoritative.
    {:ok, tasks} = Task.Supervisor.start_link()
    {:ok, %{model: Model.new(Keyword.fetch!(opts, :workers), opts),
      executor: Keyword.fetch!(opts, :executor), tasks: tasks, jobs: %{}, task_refs: %{}}}
  end

  @impl true
  def handle_call(:status, _, state) do
    {:reply, %{active: map_size(state.model.active), queued: length(state.model.queue),
      max_active: state.model.max_active, max_queue: state.model.max_queue}, state}
  end

  def handle_call({:submit, command, opts, submitted}, from, state) do
    request = request(command, opts)
    with :ok <- Request.validate(request),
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
    case Model.offer(state.model, id, request.scope) do
      {:error, code, _} -> {:reply, rejection(command, request, Error.new(code)), state}
      selection ->
        {:ok, model, target} = case selection do
          {:dispatch, model, target} -> {:ok, model, target}
          {:queued, model} -> {:ok, model, nil}
        end
        caller = Keyword.fetch!(opts, :caller)
        job = %{command: command, request: request, opts: opts, from: from,
          owner: Process.monitor(caller), timer: Process.send_after(self(), {:deadline, id}, request.budget_ms),
          deadline: System.monotonic_time(:millisecond) + request.budget_ms, task: nil, target: nil}
        next = %{state | model: model, jobs: Map.put(state.jobs, id, job)}
        {:noreply, if(is_nil(target), do: next, else: dispatch(next, id, target))}
    end
  end

  defp dispatch(state, id, target) do
    job = Map.fetch!(state.jobs, id)
    executor = state.executor
    task = Task.Supervisor.async_nolink(state.tasks, fn ->
      remaining = max(0, job.deadline - System.monotonic_time(:millisecond))
      if remaining == 0 do
        rejection(job.command, job.request, Error.new(:deadline))
      else
        opts = job.opts |> Keyword.put(:budget_ms, remaining) |> Keyword.put(:trace, job.request.trace)
          |> Keyword.put(:request_id, job.request.request_id) |> Keyword.put(:attempt_id, job.request.attempt_id)
        case job.command do
          {:invoke, _request} -> executor.invoke(target, %{job.request | budget_ms: remaining}, opts)
          {:open_scope, owner_id} -> executor.open_scope(target, owner_id, opts)
          {:close_scope, scope} -> executor.close_scope(target, scope, opts)
          {:release, scope, handles} -> executor.release(target, scope, handles, opts)
        end
      end
    end)
    %{state | jobs: Map.put(state.jobs, id, %{job | task: task, target: target}),
      task_refs: Map.put(state.task_refs, task.ref, id)}
  end

  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    case Map.fetch(state.task_refs, ref) do
      {:ok, id} ->
        job = Map.fetch!(state.jobs, id)
        Process.demonitor(ref, [:flush])
        result = validate_result(job, result)
        {:noreply, finish(state, id, result)}
      :error -> {:noreply, state}
    end
  end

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
        ids = for {id, job} <- state.jobs, job.owner == ref, do: id
        next = Enum.reduce(ids, state, fn id, acc -> finish(acc, id, :owner_gone) end)
        {:noreply, next}
    end
  end
  def handle_info(_, state), do: {:noreply, state}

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
    GenServer.reply(job.from, result)
    refs = if job.task, do: Map.delete(state.task_refs, job.task.ref), else: state.task_refs
    {model, dispatches} = Model.finish(state.model, id)
    next = %{state | jobs: jobs, task_refs: refs, model: model}
    Enum.reduce(dispatches, next, fn {key, target}, acc -> dispatch(acc, key, target) end)
  end

  defp validate_result(%{command: {:open_scope, owner_id}, target: target} = job, {:ok, %Scope{} = scope} = result) do
    if Scope.validate(scope) == :ok and scope.owner_id == owner_id and
         {scope.authority_id, scope.worker_id} == Model.identity(target),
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
    trace = Keyword.get_lazy(opts, :trace, fn -> %Trace{trace_id: id(), span_id: id()} end)
    %Request{request_id: Keyword.get_lazy(opts, :request_id, &id/0),
      attempt_id: Keyword.get_lazy(opts, :attempt_id, &id/0), trace: trace,
      budget_ms: Keyword.get(opts, :budget_ms, 5_000), scope: scope,
      operation: %Operation{namespace: "snakepit.resource", name: command |> elem(0) |> Atom.to_string(), payload: %{}}}
  end
  defp id, do: :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)

  @impl true
  def terminate(_, state) do
    if Process.alive?(state.tasks), do: Supervisor.stop(state.tasks)
    :ok
  end
end
