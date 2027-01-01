defmodule Snakepit.Pool do
  @moduledoc """
  Optional bounded scheduler over Core targets. Start independently with `workers:` and `executor:`.
  Checkout reserves capacity for the calling process. Only the endpoint sees payloads.
  Fixed local members supply a one-shot reservation over the same gate as pinned clients.
  """
  use GenServer
  @behaviour Snakepit.Core.Service
  alias Snakepit.Core.{Eligibility, Error, Executor, Outcome, Request, Scope}
  alias Snakepit.Pool.Inbox
  alias Snakepit.Pool.{Model, Observation, Subscriptions}

  def start_link(opts) do
    prepared? = Keyword.has_key?(opts, :subscription_owner)
    opts = prepare_options(opts)

    case GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name])) do
      {:ok, _} = result ->
        result

      error ->
        unless prepared?, do: Subscriptions.retire(opts[:subscription_owner])
        error
    end
  end

  def child_spec(opts) do
    opts = prepare_options(opts)
    %{id: Keyword.get(opts, :id, __MODULE__), start: {__MODULE__, :start_link, [opts]}}
  end

  # Prepared in the stable child-spec creator, before the Pool control owner.
  # A restart reuses the exact lane and cannot discard old callback debt.
  @doc false
  def prepare_options(opts) do
    normalized = member_options(opts, Keyword.get(opts, :members, []))
    executor = Keyword.fetch!(normalized, :executor)
    validate_options!(normalized, executor)

    unless Code.ensure_loaded?(executor) and
             Executor.check(executor.module_info(:exports), :invoke) == :ok,
           do: raise(ArgumentError, "pool executor must implement invoke/3")

    model = Model.new(Keyword.fetch!(normalized, :workers), normalized)
    options = Keyword.get(normalized, :executor_options, [])
    observe? = Executor.check(executor.module_info(:exports), :eligibility) == :ok

    lane =
      case Keyword.fetch(opts, :subscription_owner) do
        :error ->
          if observe?, do: Subscriptions.prepare(model.workers, executor, options), else: nil

        {:ok, nil} when not observe? ->
          nil

        {:ok, lane} ->
          unless observe? and Subscriptions.matches?(lane, model.workers, executor, options),
            do:
              raise(
                ArgumentError,
                "subscription owner does not match the original pool configuration"
              )

          lane
      end

    opts
    |> Keyword.put(:subscription_owner, lane)
    |> Keyword.update(:telemetry_sink, nil, &Observation.prepare/1)
  end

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
            withdraw(pool, id, local)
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

  defp withdraw(pool, id, local) do
    if pool do
      GenServer.cast(pool, {:checkin, id, self()})
    else
      {grant, _} = Keyword.fetch!(local, :reservation)
      send(grant, {:withdraw, grant})
    end
  end

  defp admit(server, id, {_, _, deadline} = offer) do
    if :erlang.external_size(offer) <= 32_768 do
      case Inbox.call(server, __MODULE__, {id, offer}, deadline) do
        {:reply, answer} -> answer
        :full -> {:error, :queue_full}
        {:lost, :deadline_exceeded} -> {:error, :deadline}
        _ -> {:error, :target_unavailable}
      end
    else
      {:error, :invalid_request}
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
      member_options(opts, members)

    executor = Keyword.fetch!(opts, :executor)

    unless is_atom(executor) and Code.ensure_loaded?(executor) and
             Executor.check(executor.module_info(:exports), :invoke) == :ok,
           do: raise(ArgumentError, "pool executor must implement invoke/3")

    observe? = Executor.check(executor.module_info(:exports), :eligibility) == :ok

    validate_options!(opts, executor)

    model = Model.new(Keyword.fetch!(opts, :workers), Keyword.put(opts, :observe?, observe?))
    fixed = Map.new(members, &{&1.target, &1})
    monitors = Map.new(members, &{Process.monitor(&1.pid), &1.target})
    model = Enum.reduce(members, model, &Model.update_eligibility(&2, &1.target, &1.eligibility))
    target = %Snakepit.Core.Target{authority_id: id(), selector: {:pool, id()}}

    offers = Inbox.install(__MODULE__, model.max_queue + model.max_active)

    state = %{
      offers: offers,
      model: model,
      fixed: fixed,
      monitors: monitors,
      target: target,
      executor: executor,
      executor_options: Keyword.get(opts, :executor_options, []),
      telemetry_sink: Keyword.get(opts, :telemetry_sink),
      subscription_owner: opts[:subscription_owner],
      subscription_binding: Subscriptions.bind(opts[:subscription_owner]),
      subscription_monitor:
        if(opts[:subscription_owner], do: Process.monitor(opts[:subscription_owner].pid)),
      subscription_pending: MapSet.new(),
      subscription_early: %{},
      subscriptions: %{},
      resubscribe_timer: nil,
      retry_timer: nil,
      debt: %{},
      jobs: %{}
    }

    {:ok, state, {:continue, :subscribe}}
  end

  defp validate_options!(opts, executor) do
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
      :telemetry_sink,
      :subscription_owner
    ]

    unless Keyword.keyword?(opts) and Enum.uniq(Keyword.keys(opts)) == Keyword.keys(opts) and
             Enum.all?(Keyword.keys(opts), &(&1 in keys)) and is_atom(executor) and
             executor not in [nil, true, false] and
             Keyword.keyword?(Keyword.get(opts, :executor_options, [])),
           do: raise(ArgumentError, "invalid pool configuration")
  end

  defp member_options(opts, members) do
    case members do
      [] ->
        opts

      [first | _] ->
        true = Enum.all?(members, &(&1.executor == first.executor))

        evidence =
          Enum.reduce(members, %{}, &catalog_evidence/2)

        index = Map.new(evidence, fn {id, bindings} -> {id, MapSet.new(Map.keys(bindings))} end)

        opts
        |> Keyword.delete(:members)
        |> Keyword.put(:workers, Enum.map(members, & &1.target))
        |> Keyword.put(:executor, first.executor)
        |> Keyword.put(:catalog_index, index)
    end
  end

  defp catalog_evidence(member, seen) do
    id = member.eligibility.catalog_id
    bindings = Map.get(member, :bindings)

    unless is_binary(id) and is_map(bindings) and
             MapSet.new(Map.keys(bindings)) == member.refs,
           do:
             raise(
               ArgumentError,
               "fixed members require exact catalog binding evidence"
             )

    case Map.fetch(seen, id) do
      :error -> Map.put(seen, id, bindings)
      {:ok, ^bindings} -> seen
      _ -> raise ArgumentError, "conflicting binding evidence for one catalog ID"
    end
  end

  @impl true
  def handle_continue(:subscribe, state), do: {:noreply, subscribe_missing(state)}

  defp subscribe_missing(%{model: %{observe?: false}} = state), do: state
  defp subscribe_missing(%{subscription_binding: nil} = state), do: state

  defp subscribe_missing(state) do
    next =
      Enum.reduce(state.model.workers, state, fn target, acc ->
        key = Model.key(target)

        if Map.has_key?(acc.subscriptions, key) or MapSet.member?(acc.subscription_pending, key) do
          acc
        else
          Subscriptions.request(acc.subscription_owner, acc.subscription_binding, target)
          %{acc | subscription_pending: MapSet.put(acc.subscription_pending, key)}
        end
      end)

    dispatch_ready(next)
  end

  @impl true
  def handle_call({:exclude_member, target}, _, state) do
    if target in state.model.workers do
      {:reply, :ok,
       dispatch_ready(
         reject_excluded(%{state | model: Model.exclude_member(state.model, target)})
       )}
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
       max_queue: state.model.max_queue,
       subscription_effects: Subscriptions.snapshot(state.subscription_owner),
       diagnostics: Observation.snapshot(state.telemetry_sink)
     }, state}
  end

  def handle_call(:context, _, state),
    do: {:reply, {:ok, state.target, __MODULE__, [pool: self()]}, state}

  defp checkout_offer(
         id,
         {target, {_, _, _, operation, requirements} = key, deadline},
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

        offer(state, id, key, route, deadline, remaining, from)
    end
  end

  defp offer(
         state,
         id,
         {request, _, scope, _, _} = key,
         route,
         deadline,
         remaining,
         {owner, _} = from
       ) do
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
          granted_at: nil,
          member: nil
        }

        next = %{state | model: elem(selection, 1), jobs: Map.put(state.jobs, id, job)}

        case selection do
          {:queued, _} -> {:noreply, next}
          {:dispatch, _, member} -> {:noreply, dispatch(next, id, member)}
        end
    end
  end

  defp dispatch(state, id, target, tried \\ nil) do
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

      true ->
        case Inbox.try_post(member.inbox, {:reserve, id, job.owner, job.key, job.deadline}) do
          :accepted ->
            put_in(state.jobs[id].member, member.pid)

          status ->
            retry_member(state, id, job, target, tried, status)
        end
    end
  end

  defp retry_member(state, id, job, target, tried, status) do
    state =
      if status == :unavailable,
        do: reject_excluded(%{state | model: Model.exclude_member(state.model, target)}),
        else: state

    cond do
      match?({:unavailable, scope} when not is_nil(scope), {status, job.scope}) ->
        finish(state, id, :scope_worker_unavailable)

      not Map.has_key?(state.jobs, id) ->
        state

      true ->
        key = Model.key(target)
        tried = if tried, do: MapSet.put(tried, key), else: MapSet.new([key])

        case is_nil(job.scope) && Model.reselect(state.model, id, job.route, tried) do
          {:ok, model, other} -> dispatch(%{state | model: model}, id, other, tried)
          _ -> defer(state, id, job)
        end
    end
  end

  defp defer(state, id, job) do
    case Model.defer(state.model, id, job.scope, job.route) do
      {:queued, model} -> schedule_retry(%{state | model: model})
      {:error, reason, _} -> finish(state, id, reason)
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
    Inbox.accept(state.offers, slot, wake, state, fn {id, offer}, from, state ->
      checkout_offer(id, offer, from, state)
    end)
  end

  def handle_info({:grant, id, pid, local}, state) do
    case state.jobs[id] do
      %{member: ^pid, from: from} when not is_nil(from) ->
        GenServer.reply(from, {:ok, nil, state.executor, state.model.active[id], local})

        {:noreply,
         update_in(
           state.jobs[id],
           &%{&1 | from: nil, granted: true, granted_at: System.monotonic_time(:millisecond)}
         )}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:disposition, id, pid, reason}, state)
      when reason in [:deadline, :resolved, :retired] do
    case state.jobs[id] do
      %{member: ^pid} ->
        next = if reason == :retired, do: exclude(state, id), else: state
        {:noreply, finish(next, id, reason)}

      _ ->
        debt =
          if match?(%{ticket: ^id, member: ^pid}, state.debt[id]),
            do: Map.delete(state.debt, id),
            else: state.debt

        {:noreply, %{state | debt: debt}}
    end
  end

  def handle_info({:unresponsive, id, pid}, state) do
    case state.jobs[id] do
      %{member: ^pid} = job ->
        next = exclude(state, id)
        next = if job.granted, do: record_debt(next, id, job, :unresponsive), else: next
        {:noreply, finish(next, id, :target_unavailable)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:pool_subscription, key, binding, target, event},
        %{subscription_owner: %Subscriptions{key: key}, subscription_binding: binding} = state
      ) do
    if target in state.model.workers,
      do: {:noreply, subscription_event(state, target, event)},
      else: {:noreply, state}
  end

  def handle_info(
        {:pool_subscription_owner, key, binding, _reason},
        %{subscription_owner: %Subscriptions{key: key}, subscription_binding: binding} = state
      ) do
    {:noreply, %{state | subscription_binding: nil}}
  end

  def handle_info({:DOWN, monitor, :process, _, _}, %{subscription_monitor: monitor} = state)
      when not is_nil(monitor) do
    model = Enum.reduce(state.model.workers, state.model, &Model.update_eligibility(&2, &1, nil))
    # Owner loss never recreates a lane or erases its last retained counters.
    {:noreply, %{state | subscription_binding: nil, model: model}}
  end

  def handle_info(
        {:snakepit_eligibility, _, _},
        %{subscription_binding: nil, model: %{observe?: true}} = state
      ),
      do: {:noreply, state}

  def handle_info({:snakepit_eligibility, token, %Eligibility{} = snapshot}, state) do
    case Enum.find_value(state.subscriptions, fn {_key, sub} ->
           sub.token == token && sub.target
         end) do
      nil ->
        {:noreply, remember_early_eligibility(state, token, snapshot)}

      target ->
        old = Map.get(state.model.eligibility, Model.key(target))

        valid =
          valid_snapshot?(snapshot) and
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
        subscriber_down(state, ref)

      {member, monitors} ->
        member_down(state, member, monitors)
    end
  end

  def handle_info(:retry_members, state),
    do: {:noreply, dispatch_ready(%{state | retry_timer: nil})}

  def handle_info(_, state), do: {:noreply, state}

  defp member_down(state, member, monitors) do
    model = Model.update_eligibility(state.model, member, nil) |> Model.exclude_member(member)
    next = %{state | monitors: monitors, model: model}

    next =
      Enum.reduce(state.jobs, next, fn {id, job}, acc ->
        if job.member == state.fixed[member].pid do
          fail_member_job(acc, id, job)
        else
          acc
        end
      end)

    {:noreply, dispatch_ready(reject_excluded(next))}
  end

  defp fail_member_job(acc, id, job) do
    # DOWN cannot prove containment cleanup after a grant.
    acc = if job.granted, do: record_debt(acc, id, job, :member_down), else: acc
    finish(acc, id, :target_unavailable)
  end

  defp subscriber_down(state, ref) do
    case Enum.find(state.subscriptions, fn {_, sub} -> sub.monitor == ref end) do
      {key, sub} ->
        Subscriptions.release(
          state.subscription_owner,
          state.subscription_binding,
          sub.target,
          sub.token
        )

        {:noreply,
         %{
           state
           | subscriptions: Map.delete(state.subscriptions, key),
             subscription_pending: MapSet.put(state.subscription_pending, key),
             model: Model.update_eligibility(state.model, sub.target, nil)
         }}

      nil ->
        id = Enum.find_value(state.jobs, fn {id, job} -> job.monitor == ref && id end)
        {:noreply, abandon(state, id, :caller_down)}
    end
  end

  defp subscription_event(state, target, {:ready, token, pid, snapshot, deadline}) do
    key = Model.key(target)

    if MapSet.member?(state.subscription_pending, key) and
         System.monotonic_time(:millisecond) < deadline and valid_snapshot?(snapshot) and
         {snapshot.authority_id, snapshot.worker_id} == Model.identity(target) do
      snapshot =
        case state.subscription_early[key] do
          {^token, early} ->
            if early.observed_seq > snapshot.observed_seq, do: early, else: snapshot

          _ ->
            snapshot
        end

      dispatch_ready(%{
        state
        | subscriptions:
            Map.put(state.subscriptions, key, %{
              token: token,
              monitor: Process.monitor(pid),
              target: target
            }),
          subscription_pending: MapSet.delete(state.subscription_pending, key),
          subscription_early: Map.delete(state.subscription_early, key),
          model: Model.update_eligibility(state.model, target, snapshot)
      })
    else
      Subscriptions.release(state.subscription_owner, state.subscription_binding, target, token)
      state
    end
  end

  defp subscription_event(state, target, :released) do
    key = Model.key(target)
    if sub = state.subscriptions[key], do: Process.demonitor(sub.monitor, [:flush])

    schedule_resubscribe(%{
      state
      | subscriptions: Map.delete(state.subscriptions, key),
        subscription_pending: MapSet.delete(state.subscription_pending, key),
        subscription_early: Map.delete(state.subscription_early, key),
        model: Model.update_eligibility(state.model, target, nil)
    })
  end

  defp subscription_event(state, target, {:pending, _}) do
    key = Model.key(target)
    if sub = state.subscriptions[key], do: Process.demonitor(sub.monitor, [:flush])

    %{
      state
      | subscriptions: Map.delete(state.subscriptions, key),
        subscription_pending: MapSet.put(state.subscription_pending, key),
        subscription_early: Map.delete(state.subscription_early, key),
        model: Model.update_eligibility(state.model, target, nil)
    }
  end

  defp subscription_event(state, _, _), do: state

  # At most one bounded structural update per pending target. Updates can arrive
  # while its callback is finishing; they cannot authorize work before its
  # returned token, original deadline and actual callback DOWN are admitted.
  defp remember_early_eligibility(state, token, snapshot) do
    if is_reference(token) and valid_snapshot?(snapshot) do
      target =
        Enum.find(state.model.workers, fn target ->
          Model.identity(target) == {snapshot.authority_id, snapshot.worker_id} and
            MapSet.member?(state.subscription_pending, Model.key(target))
        end)

      if target do
        key = Model.key(target)

        case state.subscription_early[key] do
          {_, old} when old.observed_seq >= snapshot.observed_seq ->
            state

          _ ->
            %{
              state
              | subscription_early: Map.put(state.subscription_early, key, {token, snapshot})
            }
        end
      else
        state
      end
    else
      state
    end
  end

  defp valid_snapshot?(%Eligibility{} = snapshot),
    do:
      is_integer(snapshot.observed_seq) and snapshot.observed_seq >= 0 and
        is_integer(snapshot.max_in_flight) and snapshot.max_in_flight > 0 and
        :erlang.external_size(snapshot) <= 32_768

  defp valid_snapshot?(_), do: false

  defp schedule_retry(%{retry_timer: nil} = state),
    do: %{state | retry_timer: Process.send_after(self(), :retry_members, 10)}

  defp schedule_retry(state), do: state

  defp reject_excluded(state) do
    Enum.reduce(Model.unavailable_scopes(state.model), state, fn id, next ->
      finish(next, id, :scope_worker_unavailable)
    end)
  end

  defp record_debt(state, id, job, cause) do
    proof = %{
      ticket: id,
      member: job.member,
      target: state.model.active[id],
      request: job.request,
      key: job.key,
      deadline: job.deadline,
      scope: job.scope,
      granted_at: job.granted_at,
      observed_at: System.monotonic_time(:millisecond),
      cause: cause
    }

    %{state | debt: Map.put(state.debt, id, proof)}
  end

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
