defmodule Snakepit.Worker.Endpoint do
  @moduledoc """
  Independently startable, serial execution authority for one guest incarnation.

  A direct call starts no pool and has no hidden admission queue. Caller identity
  is local metadata; pools preserve `:caller` when forwarding through a task.
  Unknown results quarantine the endpoint. Killing a task is not evidence that
  guest execution stopped. OS reclamation belongs to a separate Lifecycle.
  """
  use GenServer
  @behaviour Snakepit.Core.Service
  alias Snakepit.Core.{
    Attempt,
    Contract,
    Error,
    Handle,
    Operation,
    Outcome,
    Request,
    Scope,
    Trace,
    Value
  }

  alias Snakepit.Worker.Lifecycle

  def start_link(opts),
    do:
      GenServer.start_link(
        __MODULE__,
        opts,
        Keyword.take(opts, [:name])
        |> Keyword.put(:timeout, Keyword.get(opts, :start_timeout, 60_000))
      )

  def child_spec(opts),
    do: %{
      id: {__MODULE__, Keyword.fetch!(opts, :id)},
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent,
      type: :worker
    }

  @impl Snakepit.Core.Service
  def invoke(server, %Request{} = request, opts \\ []) do
    call(server, {:invoke, request, caller(opts), now()}, request)
  end

  @impl Snakepit.Core.Service
  def open_scope(server, owner_id, opts \\ []) do
    request = resource_request("open_scope", nil, %{}, opts)

    opts =
      opts
      |> Keyword.put(:request_id, request.request_id)
      |> Keyword.put(:attempt_id, request.attempt_id)
      |> Keyword.put(:trace, request.trace)

    try do
      GenServer.call(server, {:open_scope, owner_id, caller(opts), opts, now()}, :infinity)
    catch
      :exit, _ ->
        {:error,
         Error.new(:scope_open_unknown, "Scope creation may have completed", %{
           "request_id" => request.request_id,
           "attempt_id" => request.attempt_id,
           "trace_id" => request.trace.trace_id
         })}
    end
  end

  @impl Snakepit.Core.Service
  def close_scope(server, %Scope{} = scope, opts \\ []) do
    request = resource_request("close_scope", scope, %{"scope" => Scope.to_map(scope)}, opts)
    call(server, {:resource, :close_scope, request, caller(opts), now()}, request)
  end

  @impl Snakepit.Core.Service
  def release(server, %Scope{} = scope, handles, opts \\ []) do
    request =
      resource_request(
        "release",
        scope,
        %{"scope" => Scope.to_map(scope), "handles" => Enum.map(handles, &Handle.to_map/1)},
        opts
      )

    if Enum.all?(handles, &Handle.valid_for?(&1, scope)),
      do: call(server, {:resource, :release, request, caller(opts), now()}, request),
      else: Outcome.rejected(request, :stale_handle)
  end

  def status(server), do: GenServer.call(server, :status)
  def reconnect(server), do: GenServer.call(server, :reconnect, :infinity)

  defp call(server, message, request) do
    GenServer.call(server, message, :infinity)
  catch
    :exit, _ -> Outcome.unknown(request, :authority_down)
  end

  defp caller(opts), do: Keyword.get(opts, :caller, self())
  defp now, do: System.monotonic_time(:millisecond)
  defp id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    binding = Keyword.fetch!(opts, :binding)
    binding_options = Keyword.fetch!(opts, :binding_options)
    authority = Keyword.fetch!(opts, :authority_id)
    worker_id = Keyword.fetch!(opts, :id)
    epoch = Keyword.get_lazy(opts, :authority_epoch, &id/0)
    ownership = Keyword.get(opts, :ownership, :attached)
    max_scopes = Keyword.get(opts, :max_scopes, 1_024)
    max_budget = Keyword.get(opts, :max_budget_ms, 86_400_000)

    with true <- Contract.id?(authority) and Contract.id?(worker_id) and Contract.id?(epoch),
         true <-
           is_integer(max_scopes) and max_scopes > 0 and is_integer(max_budget) and
             max_budget in 1..4_294_967_295,
         :ok <- validate_ownership(ownership),
         {:ok, connection, hello} <- connect(binding, binding_options, worker_id),
         {:ok, tasks, owns_tasks} <- tasks(opts) do
      identity = %{
        authority_id: authority,
        authority_epoch: epoch,
        worker_id: worker_id,
        incarnation_id: hello.incarnation_id
      }

      if match?({:owned, _}, ownership) do
        {:owned, custodian} = ownership
        :ok = Lifecycle.attach(custodian, self(), identity)
      end

      {:ok,
       %{
         identity: identity,
         binding: binding,
         binding_options: binding_options,
         connection: connection,
         capabilities: hello.capabilities,
         tasks: tasks,
         owns_tasks: owns_tasks,
         ownership: ownership,
         eligibility: :ready,
         active: nil,
         scopes: %{},
         cleanup: [],
         max_scopes: max_scopes,
         max_budget_ms: max_budget
       }}
    else
      false -> {:stop, :invalid_endpoint_configuration}
      {:error, error} -> {:stop, error}
    end
  end

  defp tasks(opts) do
    case Keyword.get(opts, :task_supervisor) do
      nil ->
        case Task.Supervisor.start_link() do
          {:ok, pid} -> {:ok, pid, true}
          error -> error
        end

      supervisor ->
        {:ok, supervisor, false}
    end
  end

  defp validate_hello(
         %{worker_id: worker_id, incarnation_id: incarnation, capabilities: capabilities},
         worker_id
       ) do
    if Contract.id?(incarnation) and is_map(capabilities),
      do: Value.validate(capabilities),
      else: {:error, Error.new(:invalid_peer, "Peer identity or capabilities are invalid")}
  end

  defp validate_hello(_, _),
    do: {:error, Error.new(:wrong_worker, "Handshake did not identify the configured worker")}

  defp connect(binding, options, worker_id) do
    with {:ok, connection, hello} <- binding.connect(options) do
      case validate_hello(hello, worker_id) do
        :ok ->
          {:ok, connection, hello}

        {:error, _} = error ->
          binding.disconnect(connection)
          error
      end
    end
  end

  defp validate_ownership(:attached), do: :ok

  defp validate_ownership({:owned, custodian}) when is_atom(custodian) and not is_nil(custodian),
    do: :ok

  defp validate_ownership({:owned, {:via, module, _key}}) when is_atom(module), do: :ok
  defp validate_ownership(_), do: {:error, Error.new(:invalid_ownership)}

  @impl true
  def handle_call(:status, _from, state) do
    active =
      if state.active,
        do: %{
          request_id: state.active.attempt.request.request_id,
          attempt_id: state.active.attempt.request.attempt_id
        },
        else: nil

    {:reply,
     %{
       identity: state.identity,
       eligibility: state.eligibility,
       active: active,
       scope_count: map_size(state.scopes),
       ownership: ownership_kind(state.ownership)
     }, state}
  end

  def handle_call(
        {:invoke, %{operation: %Operation{namespace: "snakepit.resource"}} = request, _owner,
         _submitted},
        _from,
        state
      ),
      do: {:reply, Outcome.rejected(request, :reserved_operation), state}

  def handle_call({:invoke, request, owner, submitted}, from, state),
    do: admit(request, owner, submitted, from, :invoke, state)

  def handle_call({:resource, action, request, owner, submitted}, from, state),
    do: admit(request, owner, submitted, from, action, state)

  def handle_call({:open_scope, owner_id, owner, opts, submitted}, from, state) do
    cond do
      not Contract.id?(owner_id) ->
        {:reply, {:error, Error.new(:invalid_owner)}, state}

      map_size(state.scopes) >= state.max_scopes ->
        {:reply, {:error, Error.new(:scope_limit)}, state}

      true ->
        scope =
          struct!(
            Scope,
            Map.merge(state.identity, %{id: id(), owner_id: owner_id, generation: 0})
          )

        request = resource_request("open_scope", nil, %{"scope" => Scope.to_map(scope)}, opts)
        admit(request, owner, submitted, from, {:open_scope, scope}, state)
    end
  end

  def handle_call(:reconnect, _from, %{ownership: {:owned, _}} = state),
    do:
      {:reply,
       {:error,
        Error.new(
          :owned_restart_required,
          "Restart the owned supervision pair so its lifecycle claim is renewed"
        )}, state}

  def handle_call(:reconnect, _from, %{active: active} = state) when not is_nil(active),
    do: {:reply, {:error, Error.new(:busy)}, state}

  def handle_call(:reconnect, _from, state) do
    if map_size(state.scopes) > 0 do
      {:reply, {:error, Error.new(:live_scopes, "Close scopes before reconnecting")}, state}
    else
      case state.binding.connect(state.binding_options) do
        {:ok, connection, hello} ->
          case validate_hello(hello, state.identity.worker_id) do
            :ok ->
              if state.eligibility == :quarantined and
                   hello.incarnation_id == state.identity.incarnation_id do
                disconnect_async(state, connection)

                {:reply,
                 {:error,
                  Error.new(
                    :quiescence_unproven,
                    "The same incarnation may still be executing; reconnect cannot establish safe reuse"
                  )}, state}
              else
                disconnect_async(state, state.connection)

                identity = %{
                  state.identity
                  | authority_epoch: id(),
                    incarnation_id: hello.incarnation_id
                }

                {:reply, :ok,
                 %{
                   state
                   | connection: connection,
                     capabilities: hello.capabilities,
                     identity: identity,
                     eligibility: :ready,
                     cleanup: []
                 }}
              end

            {:error, error} ->
              disconnect_async(state, connection)
              {:reply, {:error, error}, state}
          end

        {:error, error} ->
          {:reply, {:error, error}, state}
      end
    end
  end

  defp admit(request, owner, submitted, from, action, state) do
    case Request.validate(request) do
      :ok -> admit_valid(request, owner, submitted, from, action, state)
      {:error, error} -> {:reply, public_result(action, Outcome.rejected(request, error)), state}
    end
  end

  defp admit_valid(request, owner, submitted, from, action, state) do
    request = %{request | budget_ms: request.budget_ms - max(0, now() - submitted)}

    result =
      cond do
        state.eligibility != :ready ->
          {:error, Error.new(:quarantined)}

        state.active != nil or state.cleanup != [] ->
          {:error, Error.new(:busy)}

        not is_pid(owner) or not Process.alive?(owner) ->
          {:error, Error.new(:caller_down)}

        request.budget_ms <= 0 ->
          {:error, Error.new(:deadline_exceeded)}

        request.budget_ms > state.max_budget_ms ->
          {:error, Error.new(:budget_limit)}

        true ->
          with :ok <- authorize_scope(request.scope, owner, state),
               :ok <- validate_handles(request.operation.payload, request.scope),
               do: :ok
      end

    case result do
      :ok ->
        {:noreply, dispatch(request, owner, from, action, state)}

      {:error, error} ->
        outcome = Outcome.rejected(request, error)
        {:reply, public_result(action, outcome), state}
    end
  end

  defp authorize_scope(nil, _owner, _state), do: :ok

  defp authorize_scope(%Scope{} = scope, owner, state) do
    case Map.get(state.scopes, scope.id) do
      %{scope: stored, owner: ^owner} ->
        if Scope.valid_for?(scope, state.identity) and same_scope?(scope, stored),
          do: :ok,
          else: {:error, Error.new(:stale_scope)}

      nil ->
        {:error, Error.new(:stale_scope)}

      _ ->
        {:error, Error.new(:wrong_owner)}
    end
  end

  defp same_scope?(left, right),
    do: Map.delete(Map.from_struct(left), :pool) == Map.delete(Map.from_struct(right), :pool)

  defp validate_handles(%Handle{} = handle, scope) do
    if Handle.valid_for?(handle, scope), do: :ok, else: {:error, Error.new(:stale_handle)}
  end

  defp validate_handles(%Value.Extension{value: value}, scope), do: validate_handles(value, scope)
  defp validate_handles(%_{} = _value, _scope), do: :ok
  defp validate_handles(value, scope) when is_list(value), do: validate_children(value, scope)

  defp validate_handles(value, scope) when is_map(value),
    do: validate_children(Map.values(value), scope)

  defp validate_handles(_, _), do: :ok

  defp validate_children(children, scope) do
    Enum.reduce_while(children, :ok, fn value, :ok ->
      case validate_handles(value, scope) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp dispatch(request, owner, from, action, state) do
    {attempt, [:dispatch]} = Attempt.step(Attempt.new(request), :dispatch)
    monitor = if owner, do: Process.monitor(owner), else: nil
    binding = state.binding
    connection = state.connection

    task =
      Task.Supervisor.async_nolink(state.tasks, fn -> binding.execute(connection, request) end)

    timer = Process.send_after(self(), {:request_deadline, task.ref}, request.budget_ms)

    %{
      state
      | active: %{
          attempt: attempt,
          task: task,
          timer: timer,
          owner: owner,
          owner_monitor: monitor,
          from: from,
          action: action
        }
    }
  end

  @impl true
  def handle_info({ref, result}, %{active: %{task: %{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])

    event =
      case result do
        %Outcome{} = outcome ->
          if valid_outcome?(outcome) and valid_result_for_attempt?(outcome, state.active),
            do: {:reply, outcome},
            else: {:fail, :invalid_reply}

        {:error, :not_dispatched, %Error{} = error} ->
          {:not_dispatched, error}

        {:error, :possibly_dispatched, %Error{} = error} ->
          {:fail, error}

        _ ->
          {:fail, :invalid_binding_result}
      end

    {:noreply, settle(state, event)}
  end

  def handle_info({:request_deadline, ref}, %{active: %{task: %{ref: ref}}} = state) do
    Task.shutdown(state.active.task, :brutal_kill)
    {:noreply, settle(state, :deadline)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{active: %{owner_monitor: ref}} = state) do
    Task.shutdown(state.active.task, :brutal_kill)
    {:noreply, settle(state, :caller_down)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{active: %{task: %{ref: ref}}} = state),
    do: {:noreply, settle(state, {:fail, :binding_task_down})}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {expired, live} = Enum.split_with(state.scopes, fn {_id, entry} -> entry.monitor == ref end)
    cleanup = Enum.map(expired, fn {_id, entry} -> {entry.scope, entry.trace} end)
    state = %{state | scopes: Map.new(live), cleanup: state.cleanup ++ cleanup}
    {:noreply, maybe_cleanup(state)}
  end

  def handle_info({:EXIT, pid, reason}, %{tasks: pid} = state),
    do: {:stop, {:task_supervisor_down, reason}, state}

  def handle_info(_, state), do: {:noreply, state}

  defp valid_outcome?(%Outcome{error: nil, value: value}), do: Value.validate(value) == :ok

  defp valid_outcome?(%Outcome{error: %Error{} = error}),
    do:
      is_binary(error.message) and byte_size(error.message) <= 4096 and
        Value.validate(error.details) == :ok

  defp valid_outcome?(_), do: false

  defp valid_result_for_attempt?(outcome, active) do
    resource = active.action != :invoke

    nil_resource_result =
      not resource or outcome.status != :completed or outcome.error != nil or
        is_nil(outcome.value)

    nil_resource_result and validate_handles(outcome.value, active.attempt.request.scope) == :ok
  end

  defp settle(state, event) do
    active = state.active
    {attempt, _effects} = Attempt.step(active.attempt, event)
    outcome = %{attempt.outcome | worker: Map.take(state.identity, [:worker_id, :incarnation_id])}
    Process.cancel_timer(active.timer)
    if active.owner_monitor, do: Process.demonitor(active.owner_monitor, [:flush])
    state = %{state | active: nil}
    state = apply_resource_result(active, outcome, state)

    cleanup_failed =
      active.action in [:close_scope, :cleanup] and
        (outcome.status != :completed or outcome.error != nil)

    state =
      if outcome.status == :unknown or cleanup_failed, do: quarantine(state, outcome), else: state

    if active.from, do: GenServer.reply(active.from, public_result(active.action, outcome))
    maybe_cleanup(state)
  end

  defp apply_resource_result(
         %{action: {:open_scope, scope}, owner: owner, attempt: attempt},
         %Outcome{status: :completed, error: nil},
         state
       ) do
    entry = %{
      scope: scope,
      owner: owner,
      monitor: Process.monitor(owner),
      trace: attempt.request.trace
    }

    %{state | scopes: Map.put(state.scopes, scope.id, entry)}
  end

  defp apply_resource_result(
         %{action: :close_scope, attempt: %{request: %{scope: scope}}},
         _outcome,
         state
       ),
       do: drop_scope(state, scope.id)

  defp apply_resource_result(_, _, state), do: state

  defp public_result({:open_scope, scope}, %Outcome{status: :completed, error: nil}),
    do: {:ok, scope}

  defp public_result({:open_scope, _}, %Outcome{status: :unknown} = outcome),
    do:
      {:error,
       Error.new(:scope_open_unknown, "Guest scope creation may have completed", %{
         "request_id" => outcome.request_id,
         "attempt_id" => outcome.attempt_id,
         "trace_id" => outcome.trace.trace_id
       })}

  defp public_result({:open_scope, _}, %Outcome{error: error}), do: {:error, error}
  defp public_result(_, outcome), do: outcome

  defp drop_scope(state, scope_id) do
    case Map.pop(state.scopes, scope_id) do
      {nil, _} ->
        state

      {entry, remaining} ->
        Process.demonitor(entry.monitor, [:flush])
        %{state | scopes: remaining}
    end
  end

  defp quarantine(state, outcome) do
    Enum.each(state.scopes, fn {_id, entry} -> Process.demonitor(entry.monitor, [:flush]) end)
    disconnect_async(state, state.connection)

    case state.ownership do
      {:owned, custodian} ->
        Lifecycle.retire(custodian, %{
          error: outcome.error,
          trace: outcome.trace,
          request_id: outcome.request_id,
          attempt_id: outcome.attempt_id
        })

      :attached ->
        :ok
    end

    %{state | eligibility: :quarantined, scopes: %{}, cleanup: []}
  end

  defp maybe_cleanup(
         %{active: nil, eligibility: :ready, cleanup: [{scope, trace} | remaining]} = state
       ) do
    request =
      resource_request(
        "close_scope",
        scope,
        %{"scope" => Scope.to_map(scope), "reason" => "owner_down"},
        trace: trace
      )

    dispatch(request, nil, nil, :cleanup, %{state | cleanup: remaining})
  end

  defp maybe_cleanup(state), do: state

  defp disconnect_async(state, connection) do
    binding = state.binding
    Task.Supervisor.start_child(state.tasks, fn -> binding.disconnect(connection) end)
    :ok
  end

  defp ownership_kind(:attached), do: :attached
  defp ownership_kind({:owned, _}), do: :owned

  defp resource_request(name, scope, payload, opts) do
    trace = Keyword.get_lazy(opts, :trace, fn -> %Trace{trace_id: id(), span_id: id()} end)

    %Request{
      request_id: Keyword.get_lazy(opts, :request_id, &id/0),
      attempt_id: Keyword.get_lazy(opts, :attempt_id, &id/0),
      scope: scope,
      trace: trace,
      budget_ms: Keyword.get(opts, :budget_ms, 5_000),
      operation: %Operation{namespace: "snakepit.resource", name: name, payload: payload}
    }
  end

  @impl true
  def terminate(_reason, state) do
    # Best effort only. Lifecycle's independent monitor owns reclamation after a crash.
    if state.owns_tasks, do: Process.exit(state.tasks, :shutdown)
    :ok
  end
end
