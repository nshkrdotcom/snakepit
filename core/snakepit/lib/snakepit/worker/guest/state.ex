defmodule Snakepit.Worker.Guest.State do
  @moduledoc "Deterministic serial guest policy; the shell supplies time, identities and effects."
  alias Snakepit.Core.{
    Authority,
    Attempt,
    Error,
    Frame,
    GuestMessage,
    GuestSession,
    Handle,
    Invocation,
    Operation,
    Outcome,
    Request,
    Scope
  }

  def new(profile, bootstrap, now) do
    %{
      profile: profile,
      target: bootstrap.target,
      sid: bootstrap.sid,
      hello: bootstrap.hello,
      phase: :starting,
      session: nil,
      delivery_seq: 0,
      hello_origin: nil,
      guest_grant: nil,
      selected_limits: nil,
      reply: nil,
      guest_cleanup: nil,
      facts: nil,
      acquired: false,
      acquire: nil,
      pending: %{},
      retired_tokens: [],
      monitor: nil,
      notice: nil,
      waiting: [],
      stop: nil,
      lane: false,
      active: nil,
      refreshing: nil,
      returning: nil,
      reservation: nil,
      scopes: %{},
      handles: %{},
      lease: nil,
      lease_start: nil,
      packet: nil,
      output: "",
      input: "",
      offset: 0,
      stdout: 0,
      stderr: 0,
      available: %{stdout: 0, stderr: 0},
      eof: MapSet.new(),
      reading: MapSet.new(),
      local_phase: nil,
      carrier: nil,
      carrier_preparation: nil,
      carrier_owned: false,
      final: nil,
      recent_attempt: nil,
      recent_packet: nil,
      startup_deadline: now + 10_000,
      startup_timer: nil,
      cleanup_timer: nil,
      closure_result: nil,
      now: now,
      effects: [],
      tokens: [],
      ids: %{}
    }
  end

  def step(state, {:input, event, tokens, ids}, now) do
    next = event(%{state | now: now, tokens: tokens, ids: ids, effects: []}, event)
    effects = Enum.reverse(next.effects)
    {%{next | effects: [], tokens: [], ids: %{}}, effects}
  end

  def pending?(state, token), do: Map.has_key?(state.pending, token)
  defp emit(s, effect), do: %{s | effects: [effect | s.effects]}
  defp fresh(%{tokens: [token | rest]} = s), do: {token, %{s | tokens: rest}}

  defp timer(s, deadline) do
    {token, s} = fresh(s)
    {token, emit(s, {:timer, token, deadline})}
  end

  defp cancel(s, nil), do: s
  defp cancel(s, token), do: emit(s, {:cancel_timer, token})

  defp watch(s, pid) do
    {token, s} = fresh(s)
    {token, emit(s, {:monitor, token, pid})}
  end

  defp unwatch(s, nil), do: s
  defp unwatch(s, token), do: emit(s, {:demonitor, token})

  defp command(s, command, deadline) do
    {token, s} = fresh(s)
    deadline = deadline || s.now + 5000
    trace = if s.active, do: s.active.request.trace, else: nil

    next = %{
      s
      | pending:
          Map.put(s.pending, token, %{
            command: command,
            accepted: false,
            deadline: deadline,
            phase: s.phase,
            session: s.sid
          })
    }

    {token, emit(next, {:custody, token, command, deadline, trace})}
  end

  defp issue(s, command, deadline \\ nil), do: elem(command(s, command, deadline), 1)

  defp forget_token(s, token),
    do: %{
      s
      | pending: Map.delete(s.pending, token),
        retired_tokens: Enum.take([token | s.retired_tokens], 128)
    }

  defp event(s, :start) do
    {timer, s} = timer(s, s.startup_deadline)
    {token, s} = fresh(s)

    %{
      s
      | startup_timer: timer,
        local_phase: :prepared,
        carrier_preparation: token,
        pending:
          Map.put(s.pending, token, %{
            command: :prepare_carrier,
            accepted: false,
            deadline: s.startup_deadline,
            phase: s.phase,
            session: s.sid
          })
    }
    |> emit({:prepare_carrier, token, s.startup_deadline})
  end

  defp event(%{carrier_preparation: token} = s, {:carrier_prepared, token, {:ok, bootstrap}}) do
    s = %{
      s
      | carrier_preparation: nil,
        carrier_owned: Map.get(s.profile, :channel, :stdio) != :stdio
    }

    if pending?(s, token) and s.phase == :starting and s.now < s.startup_deadline do
      s = forget_token(s, token)
      {acquire, s} = fresh(s)

      %{
        s
        | acquire: acquire,
          profile: Map.put(s.profile, :bootstrap, bootstrap),
          pending:
            Map.put(s.pending, acquire, %{
              command: :begin,
              accepted: false,
              deadline: s.startup_deadline,
              phase: s.phase,
              session: s.sid
            })
      }
      |> emit({:begin, acquire, s.startup_deadline})
    else
      closed(forget_token(s, token), s.closure_result || {:error, Error.new(:startup_expired)})
    end
  end

  defp event(%{carrier_preparation: token} = s, {:carrier_prepared, token, _}) do
    result = s.closure_result || {:error, Error.new(:carrier_preparation_failed)}
    s = %{s | carrier_preparation: nil}
    closed(forget_token(s, token), result)
  end

  defp event(s, {:carrier_prepared, _, _}), do: s

  defp event(s, :carrier_retired) do
    s = %{s | carrier_owned: false, local_phase: :closed}
    if s.closure_result, do: closed(s, s.closure_result), else: s
  end

  defp event(s, {:carrier_bound, token, :ok}) do
    if pending?(s, token),
      do: issue(forget_token(s, token), :monitor, s.startup_deadline),
      else: stale_or_fail(s, token)
  end

  defp event(s, {:carrier_bound, token, _}),
    do: fail(forget_token(s, token), :carrier_binding_failed)

  defp event(%{phase: :ready} = s, {:ready, from}) do
    if ready_io?(s),
      do: emit(s, {:reply, from, :ok}),
      else:
        if(length(s.waiting) < 16,
          do: %{s | waiting: [from | s.waiting]},
          else: emit(s, {:reply, from, {:error, Error.new(:busy)}})
        )
  end

  defp event(%{phase: :starting, waiting: waiting} = s, {:ready, from}) when length(waiting) < 16,
    do: %{s | waiting: [from | waiting]}

  defp event(s, {:ready, from}), do: emit(s, {:reply, from, {:error, Error.new(:unavailable)}})

  defp event(%{stop: nil, phase: phase} = s, {:stop, from}) when phase != :closed do
    s = %{s | stop: from}

    if s.phase == :ready and ready_io?(s) and is_nil(s.reservation) do
      s = close_deadline(%{s | phase: :closing})
      packet(s, "close", %{"fence" => s.session})
    else
      retire(s, :stopped)
    end
  end

  defp event(s, {:stop, from}), do: emit(s, {:reply, from, {:error, Error.new(:unavailable)}})

  defp event(s, {:custody, {:accepted, token}}) do
    case s.pending[token] do
      nil ->
        stale_or_fail(s, token)

      %{command: {:write, _, _, _}} = pending ->
        s = put_in(s.pending[token], %{pending | accepted: true})
        if s.active, do: put_in(s.active.dispatched, true), else: s

      pending ->
        put_in(s.pending[token], %{pending | accepted: true})
    end
  end

  defp event(s, {:custody, {:acquired, token, facts}}) do
    if token == s.acquire and pending?(s, token) and same_custody?(s, facts) and
         facts[:freshness] == :authoritative and
         facts[:containment_actual] == s.profile.containment and not is_nil(facts[:custody_ref]) do
      started =
        case facts[:lease] do
          %{started_at: at} when is_integer(at) -> at
          _ -> nil
        end

      s =
        forget_token(
          %{
            s
            | facts: facts,
              acquired: true,
              lease_start: started,
              hello: Map.put(s.hello, "custody_ref", facts[:custody_ref])
          },
          token
        )

      if s.phase == :closing do
        cleanup(s)
      else
        {binding, s} = fresh(s)

        %{
          s
          | pending:
              Map.put(s.pending, binding, %{
                command: :bind_carrier,
                accepted: false,
                deadline: s.startup_deadline,
                phase: s.phase,
                session: s.sid
              })
        }
        |> emit({:bind_carrier, binding, facts})
      end
    else
      fail(s, :invalid_custody_observation)
    end
  end

  defp event(%{phase: :closed} = s, {:custody, {:observation, _, _, _}}), do: s

  defp event(s, {:custody, {:observation, subscription, sequence, facts}}) do
    cond do
      not same_custody?(s, facts) or facts[:freshness] != :authoritative or
          facts[:containment_actual] != s.profile.containment ->
        fail(s, :invalid_custody_observation)

      is_nil(s.monitor) or s.notice != :ready ->
        if is_nil(s.notice),
          do: %{s | notice: {subscription, sequence, facts}},
          else: fail(s, :unexpected_observation)

      subscription != s.monitor ->
        fail(s, :invalid_subscription)

      true ->
        observation(s, subscription, sequence, facts)
    end
  end

  defp event(s, {:custody, {:result, token, kind, value}}) do
    case s.pending[token] do
      nil -> stale_or_fail(s, token)
      %{command: command} -> result(forget_token(s, token), command, kind, value)
    end
  end

  defp event(s, {:custody, {:retired, token, disposition}}) do
    case s.pending[token] do
      %{command: {:retire, final}} when final == s.final ->
        closed(forget_token(s, token), {:ok, disposition.final})

      nil ->
        stale_or_fail(s, token)

      _ ->
        fail(s, :invalid_retirement)
    end
  end

  defp event(s, {:custody, {:failed, token, failure}}) do
    case s.pending[token] do
      nil ->
        stale_or_fail(s, token)

      %{command: :begin} ->
        next = forget_token(s, token)

        begin_failure(next, failure)

      %{command: {:retire, _}} ->
        closed(
          forget_token(s, token),
          {:error, Error.new(:retirement_failed, "Terminal custody proof is retained")}
        )

      %{command: {:wait, :final}} ->
        closed(forget_token(s, token), {:error, Error.new(:cleanup_unconfirmed)})

      %{command: {:write, id, _, _}} ->
        next = forget_token(s, token)

        if failure.effect == :not_applied,
          do: fail(next, failure.reason),
          else: issue(next, {:await_write, id}, packet_deadline(s))

      %{command: command} when command in [:kill, :cancel] ->
        issue(forget_token(s, token), {:wait, :final}, cleanup_at(s))

      %{command: _} ->
        fail(forget_token(s, token), failure.reason)
    end
  end

  defp event(s, {:custody, {:lost, failure}}),
    do: closed(settle_waiters(s, failure.reason), {:error, failure.reason})

  defp event(s, {:offer, owner, token, request, deadline, alive}) do
    s = %{s | lane: true}

    cond do
      not alive or deadline <= s.now or s.phase != :ready ->
        reject(s, token, request, :admission_denied)

      {s.active, s.refreshing} != {nil, nil} or preparation_pending?(s) ->
        reject(s, token, request, :busy)

      not valid_scope?(s, request, owner) ->
        reject(s, token, request, :stale_scope)

      s.packet != nil and s.packet["method"] != "renew" ->
        reject(s, token, request, :busy)

      true ->
        grant(s, owner, token, request, deadline)
    end
  end

  defp event(s, {:preparation_started, token}) do
    case s.pending[token] do
      %{command: :prepare} = pending -> put_in(s.pending[token], %{pending | accepted: true})
      _ -> stale_or_fail(s, token)
    end
  end

  defp event(s, {:prepared, token, result}) do
    case s.pending[token] do
      %{command: :prepare} ->
        next = forget_token(s, token)

        cond do
          next.closure_result != nil ->
            closed(%{next | closure_result: nil}, next.closure_result)

          next.active && next.active.deadline > next.now && next.phase == :ready ->
            prepared(next, result)

          true ->
            maybe_release(next)
        end

      _ ->
        stale_or_fail(s, token)
    end
  end

  defp event(s, {:encoded, token, result}) do
    case s.pending[token] do
      %{command: :encode} ->
        next = forget_token(s, token)

        case result do
          {:ok, bytes} when is_binary(bytes) -> write(%{next | output: bytes})
          _ -> fail(next, :encoding_failed)
        end

      _ ->
        stale_or_fail(s, token)
    end
  end

  defp event(%{carrier: %{token: token} = pending} = s, {:carrier, token, :accepted}) do
    next = %{forget_token(s, token) | carrier: nil}

    next =
      if pending.kind == :packet and next.active,
        do: put_in(next.active.dispatched, true),
        else: next

    if pending.kind == :packet, do: %{next | output: ""}, else: next
  end

  defp event(%{carrier: %{token: token} = pending} = s, {:carrier, token, :busy}) do
    if s.now >= pending.deadline do
      fail(forget_token(s, token), :deadline_exceeded)
    else
      {wake, next} = timer(s, min(pending.deadline, s.now + 10))
      %{next | carrier: %{pending | wake: wake}}
    end
  end

  defp event(s, {:carrier, token, _}), do: fail(forget_token(s, token), :local_channel_lost)

  defp event(%{phase: :starting, local_phase: phase} = s, {:local, "connected"})
       when phase in [:prepared, :binding, :connected],
       do: packet(%{s | local_phase: :ready}, "hello", s.hello)

  defp event(%{local_phase: :ready, packet: packet} = s, {:local, bytes}) when not is_nil(packet),
    do: consume(s, bytes)

  defp event(%{phase: :closing, recent_packet: packet} = s, {:local, bytes})
       when not is_nil(packet), do: consume(s, bytes)

  defp event(%{phase: phase} = s, {:local, _}) when phase in [:closing, :closed], do: s
  defp event(s, {:local, _}), do: fail(s, :local_protocol_lost)
  defp event(s, :local_lost), do: fail(s, :local_channel_lost)

  defp event(s, {:reserve, pool, ticket, owner, key, deadline, alive, grant}) do
    s = %{s | lane: true}

    if s.phase == :ready and is_nil(s.reservation) and is_nil(s.active) and is_nil(s.refreshing) and
         deadline > s.now and alive do
      {watch, s} = watch(s, pool)
      {caller, s} = watch(s, owner)
      {timer, s} = timer(s, deadline)

      reservation = %{
        pool: pool,
        ticket: ticket,
        caller: owner,
        key: key,
        deadline: deadline,
        grant: grant,
        watch: watch,
        caller_monitor: caller,
        timer: timer
      }

      %{s | reservation: reservation} |> emit({:grant, pool, ticket, grant, deadline})
    else
      s
      |> emit({:unalias, grant})
      |> emit({:send, pool, {:disposition, ticket, :self, :deadline}})
      |> release_lane(:rejected)
    end
  end

  defp event(
         %{reservation: %{grant: grant, caller: owner} = reservation} = s,
         {:claim, grant, owner, token, request, deadline, alive}
       )
       when is_reference(grant) do
    next = ungrant(s)

    if deadline <= reservation.deadline and
         reservation.key == Request.checkout_key(request),
       do: event(next, {:offer, owner, token, request, deadline, alive}),
       else: reject(next, token, request, :invalid_reservation)
  end

  defp event(%{reservation: %{grant: grant}} = s, {:withdraw, grant}) when is_reference(grant),
    do: withdraw(s)

  defp event(
         %{reservation: %{grant: grant, watch: watch, caller_monitor: caller}} = s,
         {:down, monitor, _}
       )
       when is_reference(grant) and monitor in [watch, caller], do: withdraw(s)

  defp event(%{refreshing: %{monitor: monitor}} = s, {:down, monitor, _}),
    do: clear_refresh(s) |> maybe_release()

  defp event(%{active: %{monitor: monitor}} = s, {:down, monitor, _}),
    do: retire(clear_active(s), :caller_down)

  defp event(s, {:down, monitor, _}) do
    if Enum.any?(s.scopes, fn {_, entry} -> entry.monitor == monitor end),
      do: retire(s, :scope_owner_down),
      else: s
  end

  defp event(
         %{active: %{stage: :publication, token: token, owner: owner}} = s,
         {:confirm, token, owner, from, alive}
       ) do
    if Authority.confirm?(s.now, s.active.deadline, live?(s), alive) and s.phase == :ready,
      do: complete(%{s | returning: token}) |> emit({:reply, from, :ok}),
      else: retire(s, :resource_delivery_unknown) |> emit({:reply, from, :expired})
  end

  defp event(s, {:confirm, _, _, from, _}), do: emit(s, {:reply, from, :expired})

  defp event(%{carrier: %{wake: token} = carrier} = s, {:timer, token}) do
    if s.now < carrier.deadline,
      do:
        %{s | carrier: %{carrier | wake: nil}}
        |> emit({:carrier_send, carrier.token, carrier.bytes, carrier.deadline}),
      else: fail(s, :deadline_exceeded)
  end

  defp event(%{refreshing: %{timer: token} = caller} = s, {:timer, token}),
    do:
      clear_refresh(s)
      |> deliver(caller.token, Outcome.rejected(caller.request, :deadline_exceeded))
      |> maybe_release()

  defp event(%{active: %{timer: token, stage: :publication}} = s, {:timer, token}),
    do: retire(s, :resource_delivery_unknown)

  defp event(%{active: %{timer: token} = caller} = s, {:timer, token}) do
    outcome =
      if caller.dispatched,
        do: Outcome.unknown(caller.request, :deadline),
        else: Outcome.rejected(caller.request, :not_dispatched)

    finish_call(s, outcome, if(caller.dispatched, do: :deadline))
  end

  defp event(%{reservation: %{timer: token, grant: grant}} = s, {:timer, token})
       when is_reference(grant), do: withdraw(s)

  defp event(%{guest_grant: %{timer: token}, phase: :ready} = s, {:timer, token})
       when not is_nil(token), do: retire(s, :guest_grant_expired)

  defp event(
         %{guest_grant: %{renew_timer: token}, phase: :ready, lease: nil} = s,
         {:timer, token}
       )
       when not is_nil(token), do: renew_native(s)

  defp event(%{lease: %{renew_timer: token}, phase: :ready} = s, {:timer, token}),
    do: renew_native(s)

  defp event(%{lease: %{expiry: token}, phase: :ready} = s, {:timer, token}),
    do: retire(s, :lease_expired)

  defp event(%{startup_timer: token, phase: :starting} = s, {:timer, token})
       when not is_nil(token), do: retire(s, :startup_expired)

  defp event(%{cleanup_timer: {token, _}, phase: :closing} = s, {:timer, token})
       when not is_nil(token),
       do:
         closed(
           settle_waiters(s, :cleanup_unconfirmed),
           {:error, Error.new(:cleanup_unconfirmed)}
         )

  defp event(
         %{phase: :ready, refreshing: %{token: token} = caller} = s,
         {:refreshed, token, alive}
       ) do
    cond do
      not alive ->
        clear_refresh(s) |> maybe_release()

      caller.deadline <= s.now ->
        clear_refresh(s)
        |> deliver(caller.token, Outcome.rejected(caller.request, :deadline_exceeded))
        |> maybe_release()

      io_settled?(s) ->
        next = clear_refresh(s)
        event(next, {:offer, caller.owner, caller.token, caller.request, caller.deadline, true})

      true ->
        s
    end
  end

  defp event(s, _), do: s

  defp grant(s, owner, token, request, deadline) do
    with native when native in [:ok, :refresh] <- Authority.grant(s.now, deadline, s.lease),
         guest when guest in [:ok, :refresh] <- guest_grant(s.guest_grant, s.now, deadline) do
      {monitor, s} = caller_watch(s, owner)
      {timer, s} = timer(s, deadline)

      caller = %{
        owner: owner,
        token: token,
        request: request,
        deadline: deadline,
        monitor: monitor,
        timer: timer,
        dispatched: false,
        stage: :preparing,
        definition: nil,
        operation: nil
      }

      maintenance =
        (s.lease != nil and
           (s.packet != nil or s.lease.pending or MapSet.member?(s.reading, :stdout))) or
          (s.guest_grant != nil and (s.guest_grant.pending or s.guest_grant.due))

      cond do
        maintenance -> %{s | refreshing: caller}
        native == :refresh or guest == :refresh -> renew_native(%{s | refreshing: caller})
        true -> prepare(%{s | active: caller}, request, owner)
      end
    else
      {:error, error} -> reject(s, token, request, error)
    end
  end

  defp guest_grant(%{mode: "managed_lease"} = grant, now, deadline),
    do: Authority.grant(now, deadline, grant)

  defp guest_grant(grant, now, deadline) do
    if GuestSession.usable?(grant, now, deadline),
      do: :ok,
      else: {:error, Error.new(:grant_expired)}
  end

  defp prepared(next, result) do
    case result do
      {:ok, %{operation: operation, definition: definition}} ->
        active = %{next.active | operation: operation, definition: definition}

        request =
          GuestMessage.invocation(active.request, operation, active.deadline - next.now)

        packet(
          %{next | active: active},
          "invoke",
          %{"fence" => next.session, "request" => request}
        )

      {:error, error} ->
        finish_call(next, Outcome.rejected(next.active.request, error))

      _ ->
        finish_call(next, Outcome.rejected(next.active.request, :invalid_definition))
    end
  end

  defp begin_failure(next, failure) do
    if failure.effect == :not_applied,
      do: closed(settle_waiters(next, failure.reason), {:ok, %{cleanup: :not_started}}),
      else: fail(%{next | acquired: not is_nil(failure.identity)}, failure.reason)
  end

  defp same_custody?(s, facts) when is_map(facts) do
    identity = Map.get(facts, :identity)
    prior = s.facts

    is_map(identity) and Snakepit.Custody.committed?(facts) and
      (is_nil(prior) or
         (identity === prior.identity and
            facts.custody_ref === prior.custody_ref and
            facts.original_identity === prior.original_identity and
            facts.canonical_identity === prior.canonical_identity))
  end

  defp same_custody?(_, _), do: false

  defp stale_or_fail(s, token) do
    if token in s.retired_tokens or s.phase == :closed, do: s, else: fail(s, :uncorrelated_effect)
  end

  defp observation(s, subscription, sequence, facts) do
    available = %{
      stdout: if(facts.stdout, do: facts.stdout.next, else: 0),
      stderr: if(facts.stderr, do: facts.stderr.next, else: 0)
    }

    next =
      %{s | facts: facts, available: available, notice: nil}
      |> issue({:ack_monitor, subscription, sequence})
      |> drain(:stderr)
      |> drain(:stdout)

    cond do
      facts.final != nil and s.phase != :closing ->
        fail(next, :custody_terminated)

      s.phase == :starting and is_nil(s.session) and is_nil(s.packet) ->
        open_channel(s, next, facts)

      true ->
        next
    end
  end

  defp open_channel(s, next, _facts) do
    if Map.get(s.profile, :channel, :stdio) == :stdio,
      do: packet(%{next | local_phase: nil}, "hello", s.hello),
      else: next
  end

  defp monitor_ready(s, subscription) do
    next = %{s | monitor: subscription, notice: :ready}

    case s.notice do
      {^subscription, sequence, facts} -> observation(next, subscription, sequence, facts)
      nil -> next
      :ready -> next
      _ -> fail(next, :invalid_subscription)
    end
  end

  defp result(%{phase: :closing} = s, :monitor, _, _), do: s

  defp result(s, :monitor, :monitor, %{subscription: subscription}),
    do: monitor_ready(s, subscription)

  defp result(s, {:ack_monitor, subscription, _}, :ack_monitor, :ok),
    do: monitor_ready(s, subscription)

  defp result(s, :status, :status, facts) do
    valid =
      same_custody?(s, facts) and facts[:freshness] == :authoritative and
        facts[:containment_actual] == s.profile.containment and
        facts[:custody_ref] == s.facts[:custody_ref] and is_nil(facts[:final])

    cond do
      not valid ->
        fail(s, :invalid_custody_observation)

      s.phase != :ready ->
        %{s | facts: facts}

      s.guest_grant && s.guest_grant.pending ->
        next = %{s | facts: facts, guest_grant: %{s.guest_grant | pending: false, due: true}}
        if is_nil(next.active) and is_nil(next.packet), do: renew_guest(next), else: next

      true ->
        %{s | facts: facts}
    end
  end

  defp result(%{phase: :closing, packet: nil} = s, {:write, _, _, _}, _, _), do: s

  defp result(%{phase: :closing, packet: nil} = s, {op, _}, _, _)
       when op in [:await_write, :write_status], do: s

  defp result(s, {:write, id, offset, bytes}, :write, receipt),
    do: written(s, id, offset, byte_size(bytes), receipt)

  defp result(s, {op, id}, :write_receipt, receipt) when op in [:await_write, :write_status],
    do: written(s, id, s.offset, min(byte_size(s.output), 65_536), receipt)

  defp result(s, {:read, channel, cursor, maximum}, :read, read),
    do: read(s, channel, cursor, maximum, read)

  defp result(s, {:ack, channel, cursor}, :ack, %{channel: channel, cursor: cursor}),
    do: drain(%{s | reading: MapSet.delete(s.reading, channel)}, channel) |> maybe_release()

  defp result(s, :close_stdin, :close_stdin, :ok), do: issue(s, {:wait, :final}, cleanup_at(s))

  defp result(s, command, :stop, _) when command in [:kill, :cancel],
    do: issue(s, {:wait, :final}, cleanup_at(s))

  defp result(
         s,
         {:wait, :final},
         :final,
         %{cleanup: {:confirmed, scope}, containment_actual: scope} = final
       )
       when scope == s.profile.containment do
    issue(%{s | final: final}, {:retire, final}, cleanup_at(s))
  end

  defp result(s, {:wait, :final}, :final, final) when is_map(final) do
    closed(
      %{s | final: final},
      {:error,
       Error.new(
         :cleanup_unconfirmed,
         "Native final evidence does not confirm the required cleanup"
       )}
    )
  end

  defp result(%{phase: :closing} = s, {:renew, _}, _, _), do: s

  defp result(%{lease: %{seq: seq} = lease} = s, {:renew, seq}, :renew, %{
         sequence: seq,
         remaining_ms: ttl
       })
       when ttl == s.profile.ttl do
    cond do
      not live?(s) ->
        fail(s, :lease_expired)

      s.active != nil ->
        arm(s, lease.sent_at) |> then(fn next -> %{next | lease: %{next.lease | due: true}} end)

      true ->
        arm(s, lease.sent_at) |> renew_guest()
    end
  end

  defp result(%{phase: :closing} = s, command, _, _) when is_tuple(command), do: s
  defp result(s, _, _, _), do: fail(s, :invalid_custody_reply)

  defp written(s, id, offset, count, receipt) do
    valid =
      offset == s.offset and count > 0 and
        match?(%{op_id: ^id, input_offset: ^offset, accepted_bytes: ^count}, receipt)

    cond do
      valid and receipt[:state] == :written and receipt[:written_bytes] == count ->
        <<_::binary-size(^count), rest::binary>> = s.output
        write(%{s | output: rest, offset: offset + count})

      valid and receipt[:state] == :accepted ->
        issue(s, {:await_write, id}, packet_deadline(s))

      true ->
        fail(s, :write_unconfirmed)
    end
  end

  defp read(
         s,
         channel,
         cursor,
         maximum,
         %{
           channel: channel,
           cursor: cursor,
           next_cursor: next,
           data: data,
           eof?: eof,
           gap: gap
         } = read
       )
       when is_integer(next) and is_binary(data) and byte_size(data) <= maximum and
              is_boolean(eof) do
    cond do
      cursor != s[channel] or next < cursor ->
        fail(s, :invalid_stream_cursor)

      reason = read[:truncation] ->
        s = emit(s, {:diagnostic, :stream_truncated, %{channel: channel, reason: reason}})

        case channel do
          :stdout -> fail(s, :stdout_truncated)
          :stderr -> read_data(s, channel, cursor, next, data, eof)
        end

      gap != nil ->
        read_gap(s, gap, channel, cursor, next, data, eof)

      next - cursor != byte_size(data) ->
        fail(s, :invalid_stream_cursor)

      {next, eof} == {cursor, false} ->
        fail(s, :stream_no_progress)

      true ->
        read_data(s, channel, cursor, next, data, eof)
    end
  end

  defp read(s, _, _, _, _), do: fail(s, :invalid_stream_read)

  defp read_gap(s, gap, channel, cursor, next, data, eof) do
    case gap do
      {^cursor, ^next, reason} when next > cursor and data == "" and channel == :stderr ->
        s = if eof, do: %{s | eof: MapSet.put(s.eof, channel)}, else: s

        s
        |> Map.put(channel, next)
        |> emit({:diagnostic, :stderr_gap, %{bytes: next - cursor, reason: reason}})
        |> issue({:ack, channel, next})

      _ ->
        fail(s, :stdout_gap)
    end
  end

  defp read_data(s, channel, cursor, next, data, eof) do
    s = Map.put(s, channel, next)
    s = if eof, do: %{s | eof: MapSet.put(s.eof, channel)}, else: s
    s = if channel == :stdout and data != "", do: consume(s, data), else: s

    s =
      if next > cursor,
        do: issue(s, {:ack, channel, next}),
        else: %{s | reading: MapSet.delete(s.reading, channel)}

    after_read(s, channel, eof)
  end

  defp after_read(s, channel, eof) do
    cond do
      eof and channel == :stdout and s.phase == :closing ->
        cleanup(%{s | packet: nil, output: ""})

      eof and channel == :stdout and (s.input != "" or s.packet != nil) ->
        fail(s, :guest_eof)

      true ->
        maybe_release(s)
    end
  end

  defp drain(%{local_phase: phase} = s, :stdout) when not is_nil(phase) do
    if s.available.stdout > 0, do: fail(s, :unexpected_stdio), else: s
  end

  defp drain(%{output: output} = s, :stdout) when output != "", do: s

  defp drain(%{facts: facts} = s, channel)
       when is_map(facts) and is_nil(:erlang.map_get(channel, facts)), do: s

  defp drain(s, channel) do
    expected = channel == :stdout and not is_nil(s.packet)

    if not MapSet.member?(s.eof, channel) and not MapSet.member?(s.reading, channel) and
         (s.available[channel] > s[channel] or expected) do
      size = if expected, do: Frame.read_size(s.input, s.selected_limits), else: {:ok, 131_072}

      case size do
        {:ok, count} ->
          issue(
            %{s | reading: MapSet.put(s.reading, channel)},
            {:read, channel, s[channel], count},
            if(expected, do: packet_deadline(s), else: nil)
          )

        :error ->
          fail(s, :invalid_guest_frame)
      end
    else
      s
    end
  end

  defp consume(%{phase: :closing, packet: nil, recent_packet: nil} = s, _), do: s
  defp consume(%{packet: nil, recent_packet: nil} = s, _), do: fail(s, :unsolicited_guest_frame)

  defp consume(s, bytes) do
    expected = s.packet || s.recent_packet

    case Frame.feed(s.input, bytes,
           linked: is_nil(s.profile.ttl),
           request: expected,
           limits: Frame.session_limits(s.selected_limits)
         ) do
      {:ok, [], rest} ->
        %{s | input: rest}

      {:ok, [reply], ""} ->
        s = %{s | input: "", reply: reply}

        case GuestMessage.reply(reply, expected) do
          {:ok, body} ->
            terminal(s, body)

          {:refused, fence, "not_dispatched", error} when fence == s.session ->
            refused(s, error)

          _ ->
            fail(s, :invalid_guest_reply)
        end

      _ ->
        fail(s, :invalid_guest_frame)
    end
  end

  defp packet(%{delivery_seq: sequence} = s, method, _body)
       when sequence == 18_446_744_073_709_551_615 and method != "hello",
       do: fail(s, :delivery_sequence_exhausted)

  defp packet(s, method, body) do
    sequence = if method == "hello", do: 0, else: s.delivery_seq + 1
    packet = GuestMessage.request(method, s.ids.packet, body, sequence)

    packet =
      if method == "hello",
        do: GuestSession.prove_request(packet, Map.get(s.profile, :launch_secret)),
        else: packet

    {token, s} = fresh(s)

    s =
      if method == "invoke" and s.active,
        do: %{s | active: Map.put(s.active, :packet, packet)},
        else: s

    s = %{
      s
      | delivery_seq: sequence,
        hello_origin: if(method == "hello", do: s.hello_origin || s.now, else: s.hello_origin)
    }

    %{
      s
      | packet: packet,
        pending:
          Map.put(s.pending, token, %{
            command: :encode,
            accepted: false,
            deadline: packet_deadline(s),
            phase: s.phase,
            session: s.sid
          })
    }
    |> emit({:encode, token, packet})
  end

  defp refused(
         %{active: active} = s,
         %{"code" => code, "message" => message, "details" => details} = error
       )
       when not is_nil(active) and map_size(error) == 3 and is_binary(code) and is_binary(message) do
    case GuestMessage.unwrap(details) do
      {:ok, details} when is_map(details) and not is_struct(details) ->
        finish_call(
          %{s | packet: nil},
          Outcome.rejected(active.request, Error.new(code, message, details))
        )

      _ ->
        fail(s, :invalid_guest_refusal)
    end
  end

  defp refused(s, _), do: fail(s, :guest_refused)

  defp write(%{local_phase: :ready, output: bytes} = s) when bytes != "",
    do: carrier(s, bytes, :packet)

  defp write(%{output: ""} = s), do: drain(s, :stdout)

  defp write(s) do
    if packet_deadline(s) > s.now do
      size = min(byte_size(s.output), 65_536)

      issue(
        s,
        {:write, s.ids.write, s.offset, binary_part(s.output, 0, size)},
        packet_deadline(s)
      )
    else
      fail(s, :deadline_exceeded)
    end
  end

  defp carrier(s, bytes, kind) do
    {token, s} = fresh(s)
    deadline = packet_deadline(s)
    pending = %{token: token, bytes: bytes, kind: kind, deadline: deadline, wake: nil}

    %{
      s
      | carrier: pending,
        pending:
          Map.put(s.pending, token, %{
            command: :carrier,
            accepted: false,
            deadline: packet_deadline(s),
            phase: s.phase,
            session: s.sid
          })
    }
    |> emit({:carrier_send, token, bytes, deadline})
  end

  defp terminal(%{phase: :starting, packet: %{"method" => "hello"}} = s, body) do
    with true <- s.now < s.startup_deadline,
         {:ok, grant} <-
           GuestSession.admit(
             s.reply,
             s.packet,
             s.hello_origin,
             s.now,
             Map.get(s.profile, :launch_secret)
           ) do
      next = cancel(s, s.startup_timer)

      next = %{
        next
        | phase: :ready,
          session: body["fence"],
          packet: nil,
          startup_timer: nil,
          selected_limits: body["limits"],
          guest_grant: grant
      }

      next |> arm_guest(grant) |> arm(lease_started(s)) |> maybe_release()
    else
      _ -> fail(s, :invalid_hello)
    end
  end

  defp terminal(%{packet: %{"method" => "renew", "body" => request}} = s, body) do
    with true <- live?(s),
         {:ok, grant} <- GuestSession.renew(s.guest_grant, body, request, s.now) do
      arm_guest(%{s | packet: nil}, grant) |> maybe_release()
    else
      _ -> fail(s, :invalid_renewal)
    end
  end

  defp terminal(%{phase: :closing, packet: %{"method" => "close"}} = s, body) do
    if is_map(body) and map_size(body) == 2 and body["fence"] == s.session and
         GuestSession.cleanup?(body["cleanup"]) do
      next = %{s | packet: nil, guest_cleanup: body["cleanup"]}

      if s.local_phase do
        %{next | local_phase: :closed}
        |> emit(:local_close)
        |> issue({:wait, :final}, cleanup_at(s))
      else
        issue(next, :close_stdin, cleanup_at(s))
      end
    else
      fail(s, :invalid_close)
    end
  end

  defp terminal(%{active: active} = s, body) when not is_nil(active) do
    receipt =
      if is_map(body) and map_size(body) == 2 and body["fence"] == s.session,
        do:
          GuestMessage.settle(
            active.request,
            active.definition,
            s.packet["body"]["request"],
            body["outcome"]
          ),
        else: :error

    case receipt do
      %Outcome{} = receipt ->
        settle_terminal(s, active, receipt)

      _ ->
        fail(s, :invalid_guest_outcome)
    end
  end

  defp terminal(%{active: nil, recent_attempt: recent, recent_packet: packet} = s, body)
       when not is_nil(recent) and not is_nil(packet) do
    if is_map(recent.correlation) and is_map(body) and map_size(body) == 2 and
         body["fence"] == recent.correlation.fence do
      receipt =
        GuestMessage.settle(
          recent.request,
          recent.definition,
          packet["body"]["request"],
          body["outcome"]
        )

      refine_recent(s, receipt)
    else
      fail(s, :invalid_late_terminal)
    end
  end

  defp terminal(s, _), do: fail(s, :unexpected_guest_reply)

  defp settle_terminal(s, active, receipt) do
    identity = %{worker_id: s.profile.id, incarnation_id: s.session["incarnation_id"]}

    outcome =
      Authority.resolve(
        Authority.dispatch(active.request),
        {:reply, receipt},
        identity,
        s.now,
        active.deadline
      )

    next = s

    action =
      if active.operation.namespace == "snakepit.resource" and
           active.operation.name == "open_scope", do: :open_scope, else: :invoke

    cond do
      s.now >= active.deadline or not live?(s) or s.phase != :ready ->
        finish_call(next, outcome, :late_terminal) |> refine_recent(receipt)

      MapSet.member?(s.eof, :stdout) ->
        delivery =
          if Authority.publication?(action, outcome),
            do: Outcome.unknown(active.request, :resource_delivery_unknown),
            else: outcome

        finish_call(next, delivery, :guest_eof) |> refine_recent(receipt)

      true ->
        publish_terminal(next, active, action, outcome)
    end
  end

  defp publish_terminal(next, active, action, outcome) do
    case publish(next, active.owner, active.operation, active.definition, outcome) do
      {:ok, next} ->
        deliver_terminal(next, active, action, outcome)

      :error ->
        fail(next, :invalid_resource_publication)
    end
  end

  defp deliver_terminal(next, active, action, outcome) do
    if Authority.publication?(action, outcome) do
      next = put_in(next.active.stage, :publication)
      # A read ACK can arrive before the caller confirms publication. The
      # reply is already complete, so that ACK must not request another frame.
      next = %{next | packet: nil}

      emit(
        next,
        {:publication, active.token, active.owner, active.deadline, outcome,
         Outcome.unknown(active.request, :resource_delivery_unknown)}
      )
    else
      reason = if outcome.resource_safety == :quarantine, do: :invalid_foreign_result
      finish_call(next, outcome, reason)
    end
  end

  defp valid_scope?(_, %{scope: nil, operation: %Invocation{}}, _), do: true

  defp valid_scope?(
         s,
         %{scope: nil, operation: %Operation{namespace: "snakepit.resource", name: "open_scope"}},
         _
       ),
       do: map_size(s.scopes) < s.selected_limits["scopes"]

  defp valid_scope?(s, %{scope: nil, operation: %Operation{namespace: namespace}}, _)
       when namespace != "snakepit.resource",
       do: Map.get(s.profile, :access_profile, "contract_bound") != "contract_bound"

  defp valid_scope?(s, %{scope: %Scope{id: id} = scope}, owner) do
    case s.scopes[id] do
      %{scope: stored, owner: ^owner} ->
        Map.delete(Scope.to_map(scope), "pool") == Map.delete(Scope.to_map(stored), "pool")

      _ ->
        false
    end
  end

  defp valid_scope?(_, _, _), do: false

  defp prepare_call(s, request) do
    {token, s} = fresh(s)

    %{
      s
      | pending:
          Map.put(s.pending, token, %{
            command: :prepare,
            accepted: false,
            deadline: packet_deadline(s),
            phase: s.phase,
            session: s.sid
          })
    }
    |> emit({:prepare, token, s.profile.catalog, request, s.handles})
  end

  defp prepare(s, %{operation: %Invocation{}} = request, _), do: prepare_call(s, request)

  defp prepare(s, %{operation: %Operation{namespace: namespace}} = request, _)
       when namespace != "snakepit.resource" do
    if Map.get(s.profile, :access_profile, "contract_bound") != "contract_bound",
      do: prepare_call(s, request),
      else: finish_call(s, Outcome.rejected(request, :unsupported))
  end

  defp prepare(
         s,
         %{
           operation:
             %Operation{namespace: "snakepit.resource", name: "open_scope", payload: owner} = op
         },
         _
       ) do
    scope = %Scope{
      authority_id: s.target.authority_id,
      authority_epoch: s.session["authority_epoch"],
      domain_id: s.profile.id,
      domain_epoch: s.session["domain_epoch"],
      id: s.ids.scope,
      owner_id: owner
    }

    if Scope.validate(scope) == :ok,
      do: prepared_resource(s, %{op | payload: Scope.to_map(scope)}),
      else: finish_call(s, Outcome.rejected(s.active.request, :invalid_scope))
  end

  defp prepare(
         s,
         %{
           operation:
             %Operation{namespace: "snakepit.resource", name: "release", payload: handles} = op
         },
         _
       ) do
    valid =
      is_list(handles) and length(handles) <= s.selected_limits["release_batch_handles"] and
        Enum.all?(handles, fn h ->
          match?(%Handle{}, h) and Handle.valid_for?(h, s.active.request.scope) and
            s.handles[h.id] == h
        end) and
        length(Enum.uniq_by(handles, & &1.id)) == length(handles)

    if valid,
      do: prepared_resource(s, op),
      else: finish_call(s, Outcome.rejected(s.active.request, :stale_handle))
  end

  defp prepare(
         s,
         %{operation: %Operation{namespace: "snakepit.resource", name: "close_scope"} = op},
         _
       ),
       do: prepared_resource(s, op)

  defp prepare(s, _, _), do: finish_call(s, Outcome.rejected(s.active.request, :unsupported))

  defp prepared_resource(s, op) do
    active = %{s.active | operation: op}
    # The local scope allocation is only a proposal. The exact resource request
    # passes the same host admission and original deadline as ordinary calls.
    request = %{
      active.request
      | operation: op,
        requirements: if(op.name == "open_scope", do: active.request.requirements)
    }

    prepare_call(%{s | active: active}, request)
  end

  defp publish(s, _, _, _, %{status: :unknown}), do: {:ok, s}

  defp publish(
         s,
         owner,
         %Operation{namespace: "snakepit.resource", name: "open_scope", payload: value},
         _,
         %{error: nil, value: value}
       ) do
    case Scope.from_map(value) do
      {:ok, scope} ->
        {monitor, next} = watch(s, owner)

        {:ok,
         %{
           next
           | scopes:
               Map.put(next.scopes, scope.id, %{scope: scope, owner: owner, monitor: monitor})
         }}

      _ ->
        :error
    end
  end

  defp publish(
         s,
         _,
         %Operation{namespace: "snakepit.resource", name: "release", payload: handles},
         _,
         %{error: nil, value: nil}
       ),
       do: {:ok, %{s | handles: Map.drop(s.handles, Enum.map(handles, & &1.id))}}

  defp publish(s, _, %Operation{namespace: "snakepit.resource", name: "close_scope"}, _, %{
         error: nil,
         value: nil
       }) do
    scope = s.active.request.scope
    entry = s.scopes[scope.id]
    handles = Map.reject(s.handles, fn {_, handle} -> handle.scope_id == scope.id end)
    {:ok, %{unwatch(s, entry.monitor) | handles: handles, scopes: Map.delete(s.scopes, scope.id)}}
  end

  defp publish(s, _, %Operation{namespace: "snakepit.resource"}, _, %{error: error})
       when not is_nil(error),
       do: {:ok, s}

  defp publish(_, _, %Operation{namespace: "snakepit.resource"}, _, _), do: :error

  defp publish(s, _, operation, definition, %{error: error}) when not is_nil(error) do
    {:ok, drop_consumed(s, operation, definition)}
  end

  defp publish(s, _, operation, definition, %{value: value}) do
    s = drop_consumed(s, operation, definition)
    returned = Authority.returned_handles(value)

    valid =
      length(returned) == length(Enum.uniq_by(returned, & &1.id)) and
        map_size(s.handles) + length(returned) <= s.selected_limits["live_handles"] and
        Enum.all?(
          returned,
          &(Handle.valid_for?(&1, s.active.request.scope) and not Map.has_key?(s.handles, &1.id))
        )

    if valid,
      do: {:ok, %{s | handles: Enum.reduce(returned, s.handles, &Map.put(&2, &1.id, &1))}},
      else: :error
  end

  defp drop_consumed(s, operation, definition) do
    {:ok, ids} = Authority.consumed_ids(operation, definition)
    %{s | handles: Map.drop(s.handles, ids)}
  end

  defp live?(%{guest_grant: nil}), do: false

  defp live?(s),
    do:
      s.now < min(s.guest_grant.until, s.guest_grant.hard) and
        (is_nil(s.lease) or s.now < s.lease.until)

  defp arm_guest(s, grant) do
    next =
      if s.guest_grant,
        do: s |> cancel(s.guest_grant.timer) |> cancel(s.guest_grant.renew_timer),
        else: s

    {expiry, next} = timer(next, min(grant.until, grant.hard))

    {renew, next} =
      if grant.mode == "managed_lease" and s.profile.ttl == nil,
        do: timer(next, s.now + div(min(grant.until, grant.hard) - s.now, 3)),
        else: {nil, next}

    %{
      next
      | guest_grant: %{grant | timer: expiry, renew_timer: renew, pending: false, due: false}
    }
  end

  defp lease_started(%{lease_start: at}) when is_integer(at), do: at
  defp lease_started(s), do: s.now
  defp arm(%{profile: %{ttl: nil}} = s, _), do: s

  defp arm(s, started) do
    old = s.lease
    next = if old, do: s |> cancel(old.expiry) |> cancel(old.renew_timer), else: s
    seq = if old, do: old.seq + 1, else: 1
    hard = if old, do: old.hard, else: started + s.profile.hard_ms
    until = min(hard, started + s.profile.ttl)

    if until <= s.now do
      fail(next, :lease_expired)
    else
      {expiry, next} = timer(next, until)
      {renew, next} = timer(next, s.now + div(until - s.now, 3))

      %{
        next
        | lease: %{
            seq: seq,
            until: until,
            hard: hard,
            ttl: s.profile.ttl,
            reserve: s.profile.reserve_ms,
            pending: false,
            due: false,
            sent_at: started,
            renew_timer: renew,
            expiry: expiry
          }
      }
    end
  end

  defp renew_native(%{lease: %{pending: false} = lease, phase: :ready} = s) do
    if live?(s),
      do:
        issue(
          %{s | lease: %{lease | pending: true, sent_at: s.now}},
          {:renew, lease.seq},
          lease.until
        ),
      else: fail(s, :lease_expired)
  end

  # Remote Direct owns its native CHALLENGE/PING cadence in the original Sub
  # control actor. Its application grant is separate: an authoritative status
  # from that actor permits a serial guest renewal but is never a native lease.
  defp renew_native(
         %{
           lease: nil,
           phase: :ready,
           guest_grant: %{mode: "managed_lease", pending: false} = grant
         } = s
       ) do
    if live?(s),
      do:
        issue(%{s | guest_grant: %{grant | pending: true}}, :status, min(grant.until, grant.hard)),
      else: fail(s, :guest_grant_expired)
  end

  defp renew_native(s), do: s

  defp renew_guest(%{guest_grant: %{mode: "managed_lease"} = grant} = s) do
    sequence = grant.sequence + 1
    next = %{s | guest_grant: %{grant | sequence: sequence, renewal_origin: s.now}}
    packet(next, "renew", %{"fence" => s.session, "renewal_seq" => Integer.to_string(sequence)})
  end

  defp renew_guest(s), do: maybe_release(s)

  defp packet_deadline(%{active: active}) when not is_nil(active), do: active.deadline
  defp packet_deadline(%{phase: :closing} = s), do: cleanup_at(s)

  defp packet_deadline(%{guest_grant: grant, lease: lease}) when not is_nil(grant),
    do: min(min(grant.until, grant.hard), if(lease, do: lease.until, else: grant.hard))

  defp packet_deadline(s), do: s.startup_deadline

  defp caller_watch(%{reservation: %{caller_monitor: monitor} = reservation} = s, _)
       when not is_nil(monitor),
       do: {monitor, %{s | reservation: %{reservation | caller_monitor: nil}}}

  defp caller_watch(s, owner), do: watch(s, owner)
  defp clear_active(%{active: nil} = s), do: s

  defp clear_active(s) do
    next = s |> cancel(s.active.timer) |> unwatch(s.active.monitor)

    next =
      Enum.reduce(next.pending, next, fn {token, pending}, acc ->
        if pending.command == :encode or (pending.command == :prepare and not pending.accepted) or
             (not pending.accepted and
                (pending.command == :carrier or match?({:write, _, _, _}, pending.command))),
           do: forget_token(acc, token),
           else: acc
      end)

    next =
      case next.carrier do
        %{token: token, wake: wake} ->
          if pending_accepted?(next, token), do: next, else: %{cancel(next, wake) | carrier: nil}

        nil ->
          next
      end

    %{next | active: nil}
  end

  defp pending_accepted?(s, token), do: match?(%{accepted: true}, s.pending[token])

  defp clear_refresh(s) do
    next = s |> cancel(s.refreshing.timer) |> unwatch(s.refreshing.monitor)
    %{next | refreshing: nil}
  end

  defp remember_call(s, caller, outcome) do
    packet = Map.get(caller, :packet)

    correlation =
      if packet,
        do: %{
          call_id: packet["call_id"],
          delivery_seq: packet["delivery_seq"],
          fence: packet["body"]["fence"]
        }

    digest = if outcome.status == :completed and s.reply, do: terminal_digest(s.reply)

    evidence =
      Attempt.evidence(caller.request, Map.get(caller, :definition), correlation, outcome, digest)

    %{s | recent_attempt: evidence, recent_packet: packet}
  end

  defp refine_recent(%{recent_attempt: nil} = s, _), do: s

  defp refine_recent(s, receipt) do
    case Attempt.refine(
           s.recent_attempt,
           s.recent_attempt.correlation,
           receipt,
           terminal_digest(s.reply)
         ) do
      {:refined, evidence, metadata} ->
        emit(%{s | recent_attempt: evidence}, {:evidence, metadata})

      {:fault, reason, _} ->
        fail(s, reason)

      _ ->
        s
    end
  end

  defp terminal_digest(nil), do: nil

  defp terminal_digest(reply) do
    <<_::32, payload::binary>> = Frame.encode(reply)
    :crypto.hash(:sha256, payload)
  end

  defp finish_call(s, outcome, retirement \\ nil)
  defp finish_call(%{active: nil} = s, _, _), do: s

  defp finish_call(s, outcome, retirement) do
    caller = s.active
    remembered = remember_call(s, caller, outcome)
    next = %{clear_active(remembered) | packet: nil, output: ""}
    next = deliver(next, caller.token, outcome)
    if retirement, do: retire(next, retirement), else: resume_idle(next)
  end

  defp deliver(s, token, outcome),
    do: emit(%{s | returning: token}, {:deliver, token, outcome})

  defp return_to_caller(%{returning: nil} = s), do: s

  defp return_to_caller(s),
    do: emit(%{s | returning: nil}, {:call_return, s.returning})

  defp complete(s), do: resume_idle(%{clear_active(s) | packet: nil, output: ""})

  defp resume_idle(next) do
    if (next.lease && next.lease.due) || (next.guest_grant && next.guest_grant.due),
      do: renew_guest(next),
      else: maybe_release(next)
  end

  defp io_settled?(s),
    do:
      s.packet == nil and s.active == nil and MapSet.size(s.reading) == 0 and
        not preparation_pending?(s) and
        is_nil(s.carrier) and (is_nil(s.lease) or not s.lease.pending) and
        (is_nil(s.guest_grant) or not s.guest_grant.pending)

  defp preparation_pending?(s),
    do: Enum.any?(s.pending, fn {_, pending} -> pending.command == :prepare end)

  defp ready_io?(s), do: io_settled?(s) and is_nil(s.refreshing)

  defp maybe_release(s) do
    cond do
      s.phase != :ready ->
        return_to_caller(s)

      io_settled?(s) and MapSet.member?(s.eof, :stdout) ->
        retire(s, :guest_eof)

      io_settled?(s) and s.refreshing != nil ->
        emit(s, {:refresh, s.refreshing.token, s.refreshing.owner})

      ready_io?(s) and not match?(%{grant: grant} when is_reference(grant), s.reservation) ->
        next = release_lane(s, :resolved)
        next = Enum.reduce(s.waiting, next, &emit(&2, {:reply, &1, :ok}))
        %{next | waiting: []}

      true ->
        s
    end
  end

  defp release_lane(s, disposition) do
    next = if s.reservation, do: s |> ungrant() |> unwatch(s.reservation.caller_monitor), else: s

    next =
      if next.lane and next.phase == :ready and disposition in [:resolved, :rejected],
        do: emit(next, :release_lane),
        else: next

    next =
      if s.reservation != nil and disposition != :unresolved do
        emit(
          next,
          {:send, s.reservation.pool, {:disposition, s.reservation.ticket, :self, disposition}}
        )
      else
        next
      end

    return_to_caller(%{next | reservation: nil, lane: false})
  end

  defp ungrant(%{reservation: %{grant: nil}} = s), do: s

  defp ungrant(%{reservation: r} = s) do
    next = s |> cancel(r.timer) |> unwatch(r.watch) |> emit({:unalias, r.grant})
    %{next | reservation: %{r | grant: nil, timer: nil, watch: nil}}
  end

  defp withdraw(s) do
    monitor = s.reservation.caller_monitor
    next = s |> ungrant() |> unwatch(monitor)
    next = put_in(next.reservation.caller_monitor, nil)
    maybe_release(next)
  end

  defp reject(s, token, request, reason),
    do: deliver(s, token, Outcome.rejected(request, reason)) |> maybe_release()

  defp settle_waiters(s, reason) do
    error = if is_struct(reason, Error), do: reason, else: Error.new(reason)
    next = Enum.reduce(s.waiting, s, &emit(&2, {:reply, &1, {:error, error}}))
    next = %{next | waiting: []}

    next =
      if next.refreshing do
        caller = next.refreshing

        clear_refresh(next)
        |> deliver(caller.token, Outcome.rejected(caller.request, error))
        |> return_to_caller()
      else
        next
      end

    if next.active do
      caller = next.active

      outcome =
        if caller.dispatched,
          do: Outcome.unknown(caller.request, error),
          else: Outcome.rejected(caller.request, error)

      cleared = next |> remember_call(caller, outcome) |> clear_active()

      if caller.stage == :publication,
        do: cleared,
        else: deliver(cleared, caller.token, outcome) |> return_to_caller()
    else
      next
    end
  end

  defp close_deadline(%{cleanup_timer: nil} = s) do
    {timer, next} = timer(s, s.now + 8000)
    %{next | cleanup_timer: {timer, s.now + 8000}}
  end

  defp close_deadline(s), do: s
  defp cleanup_at(%{cleanup_timer: {_, deadline}}), do: deadline
  defp cleanup_at(s), do: s.now + 8000
  defp retire(%{phase: :closed} = s, _), do: s

  defp retire(%{acquire: nil} = s, reason),
    do: closed(settle_waiters(s, reason), {:ok, %{cleanup: :not_started}})

  defp retire(%{phase: :closing} = s, reason),
    do: settle_waiters(s, reason) |> return_to_caller()

  defp retire(s, reason) do
    next =
      s
      |> settle_waiters(reason)
      |> return_to_caller()
      |> cancel(s.startup_timer)
      |> close_deadline()

    next =
      if next.lease,
        do: next |> cancel(next.lease.expiry) |> cancel(next.lease.renew_timer),
        else: next

    next = %{next | phase: :closing, packet: nil, output: "", startup_timer: nil}
    issue(next, :kill, cleanup_at(next))
  end

  defp fail(%{phase: :closed} = s, _), do: s

  defp fail(%{phase: :closing} = s, reason) do
    next = settle_waiters(s, reason)
    cleanup(%{next | packet: nil, output: ""})
  end

  defp fail(s, reason), do: retire(s, reason)

  defp cleanup(s) do
    if Enum.any?(s.pending, fn {_, p} ->
         p.command in [:kill, :cancel, {:wait, :final}] or match?({:retire, _}, p.command)
       end), do: s, else: issue(s, :kill, cleanup_at(s))
  end

  defp closed(s, result) do
    reason =
      case result do
        {:error, %Error{} = error} -> error
        _ -> :endpoint_lost
      end

    s = settle_waiters(s, reason)

    if preparation_pending?(s) or s.carrier_preparation != nil or s.carrier_owned do
      # Native cessation cannot release the independent preparation worker's
      # capacity. Its original owner and Pool disposition remain until DOWN.
      next = cancel(s, if(s.cleanup_timer, do: elem(s.cleanup_timer, 0)))
      next = %{next | phase: :closing, closure_result: result, cleanup_timer: nil}

      if next.carrier_owned and next.local_phase != :closed,
        do: %{next | local_phase: :closed} |> emit(:local_close),
        else: next
    else
      finish_closed(s, result)
    end
  end

  defp finish_closed(s, result) do
    result =
      case {result, s.guest_cleanup} do
        {{:ok, _}, %{"state" => "unresolved"} = cleanup} ->
          {:error,
           Error.new(
             :foreign_cleanup_unresolved,
             "Native retirement does not establish foreign finalizer success",
             cleanup
           )}

        _ ->
          result
      end

    s = s |> cancel(s.startup_timer) |> cancel(if(s.cleanup_timer, do: elem(s.cleanup_timer, 0)))
    s = if s.lease, do: s |> cancel(s.lease.expiry) |> cancel(s.lease.renew_timer), else: s

    s =
      if s.guest_grant,
        do: s |> cancel(s.guest_grant.timer) |> cancel(s.guest_grant.renew_timer),
        else: s

    s = Enum.reduce(s.scopes, s, fn {_, entry}, acc -> unwatch(acc, entry.monitor) end)
    # Only completed provider retirement discharges the Pool's physical debt.
    # Otherwise its member DOWN retains the exact granted ticket for recovery.
    disposition = if match?({:ok, _}, result), do: :retired, else: :unresolved
    s = release_lane(s, disposition) |> emit(:shutdown)
    s = if s.stop, do: emit(s, {:reply, s.stop, result}), else: s

    %{
      s
      | phase: :closed,
        stop: nil,
        handles: %{},
        scopes: %{},
        packet: nil,
        pending: %{},
        carrier: nil
    }
  end
end
