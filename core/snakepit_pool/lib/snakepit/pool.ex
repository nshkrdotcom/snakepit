defmodule Snakepit.Pool do
  @moduledoc """
  Optional bounded scheduler over Core targets. Start independently with `workers:` and `executor:`.
  Checkout reserves capacity for the calling process. Only the endpoint sees payloads.
  Fixed local members supply a one-shot reservation over the same gate as pinned clients.
  """
  use GenServer
  @behaviour Snakepit.Core.Service
  alias Snakepit.Pool.Observation
  alias Snakepit.Core.{Eligibility, Error, Executor, Outcome, Request, Scope}
  alias Snakepit.Pool.Model
  alias Snakepit.Inbox

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  def child_spec(opts),
    do: %{id: Keyword.get(opts, :id, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  @impl Snakepit.Core.Service
  def invoke(server, request, opts \\ []), do: call(server, {:invoke, request}, opts)
  @impl Snakepit.Core.Service
  def open_scope(server, owner_id, opts \\ []), do: call(server, {:open_scope, owner_id}, opts)
  @impl Snakepit.Core.Service
  def close_scope(server, scope, opts \\ []), do: call(server, {:close_scope, scope}, opts)
  @impl Snakepit.Core.Service
  def release(server, scope, handles, opts \\ []),
    do: call(server, {:release, scope, handles}, opts)

  def context(server), do: GenServer.call(server, :context)
  def exclude_member(server, target), do: GenServer.call(server, {:exclude_member, target})
  def status(server), do: GenServer.call(server, :status)

  defp call(%Snakepit.Core.Target{} = target, command, opts) do
    checkout(Keyword.fetch!(opts, :pool), target, command, Keyword.delete(opts, :pool))
  end

  defp call(server, command, opts), do: checkout(server, nil, command, opts)

  defp checkout(server, target, command, opts) do
    start = System.monotonic_time(:millisecond)
    r = request(command, opts)

    with :ok <- Request.ingress(r),
         true <- Keyword.get(opts, :caller, self()) == self() do
      deadline = start + r.budget_ms
      id = make_ref()

      offer = {target, Request.checkout_key(r), deadline}

      case admit(server, id, offer) do
        {:ok, pool, executor, member, local} ->
          try do
            run(command, r, executor, member, Keyword.merge(opts, local), deadline)
          after
            # A claim consumes the endpoint alias. Only a return before
            # claim can deliver this withdrawal.
            if pool do
              GenServer.cast(pool, {:checkin, id, self()})
            else
              {grant, _} = Keyword.fetch!(local, :reservation)
              send(grant, {:withdraw, grant})
            end
          end

        {:error, code} ->
          rejection(command, r, Error.new(code))
      end
    else
      false -> rejection(command, r, Error.new(:invalid_owner))
      {:error, error} -> rejection(command, r, error)
    end
  catch
    :exit, _ -> rejection(command, request(command, opts), Error.new(:target_unavailable))
  end

  # A local locator lives exactly as long as this coordinator. No registry
  # process or application-wide table, even when the pool has no name.
  defp admit(server, id, {_, _, deadline} = offer) do
    with pid when is_pid(pid) and node(pid) == node() <- GenServer.whereis(server),
         {_, inbox} <- :erlang.process_info(pid, {:dictionary, __MODULE__}),
         true <- :erlang.external_size(offer) <= 32_768 do
      ref = :erlang.monitor(:process, pid, [{:alias, :demonitor}])

      try do
        if Inbox.post(inbox, {id, ref, offer}) do
          receive do
            {[:alias | ^ref], answer} -> answer
            {:DOWN, ^ref, _, _, _} -> {:error, :target_unavailable}
          after
            max(0, deadline - System.monotonic_time(:millisecond)) -> {:error, :deadline}
          end
        else
          {:error, :queue_full}
        end
      after
        Process.demonitor(ref, [:flush])
      end
    else
      false -> {:error, :invalid_request}
      _ -> {:error, :target_unavailable}
    end
  end

  defp run(command, request, executor, target, opts, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with :ok <- Executor.admit_shape(executor.module_info(:exports), request),
         true <- remaining > 0 do
      opts =
        Keyword.merge(opts,
          caller: self(),
          budget_ms: remaining,
          trace: request.trace,
          request_id: request.request_id,
          attempt_id: request.attempt_id
        )

      result =
        case command do
          {:invoke, _} -> executor.invoke(target, %{request | budget_ms: remaining}, opts)
          {:open_scope, owner} -> executor.open_scope(target, owner, opts)
          {:close_scope, scope} -> executor.close_scope(target, scope, opts)
          {:release, scope, handles} -> executor.release(target, scope, handles, opts)
        end

      validate_result(
        %{command: command, request: request, target: target},
        result
      )
    else
      false -> rejection(command, request, Error.new(:deadline))
      {:error, error} -> rejection(command, request, error)
    end
  catch
    _, _ -> uncertainty(command, request, :executor_lost)
  end

  @impl true
  def init(opts) do
    members = Keyword.get(opts, :members, [])

    opts =
      case members do
        [] ->
          opts

        [first | _] ->
          true = Enum.all?(members, &(&1.executor == first.executor))
          index = Map.new(members, &{&1.eligibility.catalog_id, &1.refs})

          opts
          |> Keyword.delete(:members)
          |> Keyword.put(:workers, Enum.map(members, & &1.target))
          |> Keyword.put(:executor, first.executor)
          |> Keyword.put(:catalog_index, index)
      end

    executor = Keyword.fetch!(opts, :executor)

    unless is_atom(executor) and Code.ensure_loaded?(executor) and
             Executor.check(executor.module_info(:exports), :invoke) == :ok,
           do: raise(ArgumentError, "pool executor must implement invoke/3")

    observe? = Executor.check(executor.module_info(:exports), :eligibility) == :ok

    keys = [
      :id,
      :name,
      :workers,
      :executor,
      :executor_options,
      :max_active,
      :max_queue,
      :policy,
      :catalog_index,
      :telemetry_sink
    ]

    unless Keyword.keyword?(opts) and Enum.uniq(Keyword.keys(opts)) == Keyword.keys(opts) and
             Enum.all?(Keyword.keys(opts), &(&1 in keys)) and is_atom(executor) and
             executor not in [nil, true, false] and
             Keyword.keyword?(Keyword.get(opts, :executor_options, [])),
           do: raise(ArgumentError, "invalid pool configuration")

    model = Model.new(Keyword.fetch!(opts, :workers), Keyword.put(opts, :observe?, observe?))
    fixed = Map.new(members, &{&1.target, &1})
    monitors = Map.new(members, &{Process.monitor(&1.pid), &1.target})
    model = Enum.reduce(members, model, &Model.update_eligibility(&2, &1.target, &1.eligibility))
    target = %Snakepit.Core.Target{authority_id: id(), selector: {:pool, id()}}

    offers = Inbox.new(model.max_queue + model.max_active)
    Process.put(__MODULE__, offers)

    state = %{
      offers: offers,
      model: model,
      fixed: fixed,
      monitors: monitors,
      target: target,
      executor: executor,
      executor_options: Keyword.get(opts, :executor_options, []),
      telemetry_sink: Keyword.get(opts, :telemetry_sink),
      subscriptions: %{},
      resubscribe_timer: nil,
      debt: %{},
      jobs: %{}
    }

    {:ok, state, {:continue, :subscribe}}
  end

  @impl true
  def handle_continue(:subscribe, state), do: {:noreply, subscribe_missing(state)}

  defp subscribe_missing(%{model: %{observe?: false}} = state), do: state

  defp subscribe_missing(state) do
    next =
      Enum.reduce(state.model.workers, state, fn target, acc ->
        key = Model.key(target)

        if Map.has_key?(acc.subscriptions, key) do
          acc
        else
          case acc.executor.subscribe(target, self(), acc.executor_options) do
            {:ok, token, pid, %Eligibility{} = snapshot}
            when is_pid(pid) and is_reference(token) ->
              if {snapshot.authority_id, snapshot.worker_id} != Model.identity(target) do
                if function_exported?(acc.executor, :unsubscribe, 3),
                  do: acc.executor.unsubscribe(target, token, acc.executor_options)

                acc
              else
                %{
                  acc
                  | subscriptions:
                      Map.put(acc.subscriptions, key, %{
                        token: token,
                        monitor: Process.monitor(pid),
                        target: target
                      }),
                    model: Model.update_eligibility(acc.model, target, snapshot)
                }
              end

            _ ->
              acc
          end
        end
      end)

    next =
      if map_size(next.subscriptions) < length(next.model.workers),
        do: schedule_resubscribe(next),
        else: next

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
    {:reply,
     %{
       active: map_size(state.model.active),
       excluded: MapSet.size(state.model.excluded_members),
       unresolved: map_size(state.debt),
       queued: length(state.model.queue),
       max_active: state.model.max_active,
       max_queue: state.model.max_queue
     }, state}
  end

  def handle_call(:context, _, state),
    do: {:reply, {:ok, state.target, __MODULE__, [pool: self()]}, state}

  defp checkout_offer(
         id,
         {target, {request, _, scope, operation, requirements} = key, deadline},
         {owner, _} = from,
         state
       ) do
    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      not Process.alive?(owner) ->
        {:reply, {:error, :invalid_owner}, state}

      target != nil and target != state.target ->
        {:reply, {:error, :invalid_target}, state}

      remaining <= 0 ->
        {:reply, {:error, :deadline}, state}

      true ->
        route =
          {requirements,
           case operation do
             {:contract, _} -> operation
             {namespace, _} -> namespace
           end}

        case Model.offer(state.model, id, scope, route) do
          {:error, code, _} ->
            {:reply, {:error, code}, state}

          selection ->
            job = %{
              from: from,
              owner: owner,
              monitor: Process.monitor(owner),
              scope: scope,
              request: request,
              key: key,
              deadline: deadline,
              route: route,
              timer: Process.send_after(self(), {:deadline, id}, remaining),
              granted: false,
              member: nil
            }

            next = %{state | model: elem(selection, 1), jobs: Map.put(state.jobs, id, job)}

            case selection do
              {:queued, _} -> {:noreply, next}
              {:dispatch, _, member} -> {:noreply, dispatch(next, id, member)}
            end
        end
    end
  end

  defp dispatch(state, id, target, tried \\ MapSet.new()) do
    job = Map.fetch!(state.jobs, id)

    member = state.fixed[target]

    cond do
      job.deadline <= System.monotonic_time(:millisecond) ->
        finish(state, id, :deadline)

      not Process.alive?(job.owner) ->
        finish(state, id, :caller_down)

      is_nil(member) ->
        GenServer.reply(job.from, {:ok, self(), state.executor, target, state.executor_options})
        put_in(state.jobs[id].from, nil)

      Inbox.post(member.inbox, {:reserve, id, job.owner, job.key, job.deadline}) ->
        put_in(state.jobs[id].member, member.pid)

      true ->
        tried = MapSet.put(tried, Model.key(target))

        case is_nil(job.scope) && Model.reselect(state.model, id, job.route, tried) do
          {:ok, model, other} -> dispatch(%{state | model: model}, id, other, tried)
          _ -> finish(state, id, :busy)
        end
    end
  end

  @impl true
  def handle_cast({:checkin, id, owner}, state) do
    case state.jobs[id] do
      %{owner: ^owner, member: nil, from: nil} -> {:noreply, finish(state, id, :returned)}
      _ -> {:noreply, state}
    end
  end

  @impl true
  def handle_info({:inbox, slot, wake}, state) do
    case Inbox.take(state.offers, slot, wake) do
      {owner, {id, ref, offer}} ->
        Inbox.release(elem(state.offers, 0), slot)
        from = {owner, [:alias | ref]}

        case checkout_offer(id, offer, from, state) do
          {:reply, result, next} ->
            GenServer.reply(from, result)
            {:noreply, next}

          other ->
            other
        end

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:grant, id, pid, local}, state) do
    case state.jobs[id] do
      %{member: ^pid, from: from} when not is_nil(from) ->
        GenServer.reply(from, {:ok, nil, state.executor, state.model.active[id], local})
        {:noreply, update_in(state.jobs[id], &%{&1 | from: nil, granted: true})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:disposition, id, pid, reason}, state) when reason in [:deadline, :resolved, :retired] do
    case state.jobs[id] do
      %{member: ^pid} ->
        next = if reason == :retired, do: exclude(state, id), else: state
        {:noreply, finish(next, id, reason)}

      _ ->
        debt = if state.debt[id] == pid, do: Map.delete(state.debt, id), else: state.debt
        {:noreply, %{state | debt: debt}}
    end
  end

  def handle_info({:unresponsive, id, pid}, state) do
    case state.jobs[id] do
      %{member: ^pid} = job ->
        next = exclude(state, id)
        next = if job.granted, do: put_in(next.debt[id], pid), else: next
        {:noreply, finish(next, id, :target_unavailable)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:snakepit_eligibility, token, %Eligibility{} = snapshot}, state) do
    case Enum.find_value(state.subscriptions, fn {_key, sub} ->
           if sub.token == token, do: sub.target
         end) do
      nil ->
        {:noreply, state}

      target ->
        old = Map.get(state.model.eligibility, Model.key(target))

        valid =
          {snapshot.authority_id, snapshot.worker_id} == Model.identity(target) and
            (is_nil(old) or snapshot.observed_seq > old.observed_seq)

        if valid,
          do:
            {:noreply,
             dispatch_ready(%{
               state
               | model: Model.update_eligibility(state.model, target, snapshot)
             })},
          else: {:noreply, state}
    end
  end

  def handle_info(:resubscribe, state),
    do: {:noreply, subscribe_missing(%{state | resubscribe_timer: nil})}

  def handle_info({:deadline, id}, state) do
    {:noreply, abandon(state, id, :deadline)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, ref) do
      {nil, _} ->
        case Enum.find(state.subscriptions, fn {_, sub} -> sub.monitor == ref end) do
          {key, sub} ->
            {:noreply,
             schedule_resubscribe(%{
               state
               | subscriptions: Map.delete(state.subscriptions, key),
                 model: Model.update_eligibility(state.model, sub.target, nil)
             })}

          nil ->
            id = Enum.find_value(state.jobs, fn {id, job} -> job.monitor == ref && id end)
            {:noreply, abandon(state, id, :caller_down)}
        end

      {member, monitors} ->
        model = Model.update_eligibility(state.model, member, nil) |> Model.exclude_member(member)
        next = %{state | monitors: monitors, model: model}

        next =
          Enum.reduce(state.jobs, next, fn {id, job}, acc ->
            if job.member == state.fixed[member].pid do
              # DOWN cannot prove containment cleanup after a grant.
              acc = if job.granted, do: put_in(acc.debt[id], job.member), else: acc
              finish(acc, id, :target_unavailable)
            else
              acc
            end
          end)

        {:noreply, dispatch_ready(next)}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  defp schedule_resubscribe(%{resubscribe_timer: nil} = state),
    do: %{state | resubscribe_timer: Process.send_after(self(), :resubscribe, 500)}

  defp schedule_resubscribe(state), do: state

  defp dispatch_ready(state) do
    {model, dispatches} = Model.refresh(state.model)

    Enum.reduce(dispatches, %{state | model: model}, fn {id, target}, acc ->
      dispatch(acc, id, target)
    end)
  end

  defp exclude(state, id) do
    %{state | model: Model.exclude_member(state.model, state.model.active[id])}
  end

  # A caller deadline does not discharge a physical member. The endpoint
  # monitors its owner itself. Only exclude on a separate supervision bound.
  defp abandon(state, id, reason) do
    case state.jobs[id] do
      %{member: pid} = job when is_pid(pid) ->
        if job.from, do: GenServer.reply(job.from, {:error, reason})
        Process.cancel_timer(job.timer)
        Process.demonitor(job.monitor, [:flush])
        timer = Process.send_after(self(), {:unresponsive, id, pid}, 10_000)
        put_in(state.jobs[id], %{job | from: nil, timer: timer})

      _ ->
        finish(state, id, reason)
    end
  end

  defp finish(state, id, reason) do
    case Map.pop(state.jobs, id) do
      {nil, _} ->
        state

      {job, jobs} ->
        Process.cancel_timer(job.timer)
        Process.demonitor(job.monitor, [:flush])
        if job.from, do: GenServer.reply(job.from, {:error, reason})

        Observation.emit(state.telemetry_sink, [:snakepit, :pool, :settlement], %{}, %{
          request_id: job.request
        })

        {model, dispatches} = Model.finish(state.model, id)

        Enum.reduce(dispatches, %{state | jobs: jobs, model: model}, fn {key, target}, acc ->
          dispatch(acc, key, target)
        end)
    end
  end

  defp validate_result(
         %{command: {:open_scope, owner_id}, target: target} = job,
         {:ok, %Scope{} = scope} = result
       ) do
    if Scope.validate(scope) == :ok and scope.owner_id == owner_id and
         {scope.authority_id, scope.domain_id} == Model.identity(target),
       do: result,
       else: uncertainty(job.command, job.request, :invalid_scope)
  end

  defp validate_result(%{command: {:open_scope, _}}, {:error, %Error{}} = result), do: result

  defp validate_result(%{command: {:open_scope, _}} = job, _),
    do: uncertainty(job.command, job.request, :invalid_scope)

  defp validate_result(job, %Outcome{} = result) do
    if Outcome.valid_for?(result, job.request),
      do: result,
      else: uncertainty(job.command, job.request, :invalid_settlement)
  end

  defp validate_result(job, _), do: uncertainty(job.command, job.request, :invalid_settlement)

  defp rejection({:open_scope, _}, _, error), do: {:error, error}
  defp rejection(_, request, error), do: Outcome.rejected(request, error)

  defp uncertainty({:open_scope, _}, request, code),
    do:
      {:error,
       Error.new(:scope_open_unknown, "scope creation may have completed", %{
         "cause" => to_string(code),
         "request_id" => request.request_id,
         "attempt_id" => request.attempt_id,
         "trace_id" => request.trace.trace_id
       })}

  defp uncertainty(_, request, code), do: Outcome.unknown(request, code)

  defp request({:invoke, request}, _), do: request

  defp request(command, opts) do
    scope =
      case command do
        {:open_scope, _} -> nil
        {:close_scope, scope} -> scope
        {:release, scope, _} -> scope
      end

    Request.resource(command |> elem(0) |> Atom.to_string(), scope, %{}, resource_ids(opts))
  end

  defp resource_ids(opts) do
    opts
    |> Keyword.put_new_lazy(:request_id, &id/0)
    |> Keyword.put_new_lazy(:attempt_id, &id/0)
    |> Keyword.put_new_lazy(:trace, fn ->
      %Snakepit.Core.Trace{
        trace_id: id(),
        span_id: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      }
    end)
  end

  defp id, do: :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
end
