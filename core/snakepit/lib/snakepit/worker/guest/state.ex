defmodule Snakepit.Worker.Guest.State do
  @moduledoc "Deterministic serial guest policy; the shell supplies time, identities and effects."
  alias Snakepit.Core.{
    Authority,
    Error,
    Frame,
    GuestMessage,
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
      scope: nil,
      owner: nil,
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
      final: nil,
      last_outcome: nil,
      startup_deadline: now + 10_000,
      startup_timer: nil,
      cleanup_timer: nil,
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
      | acquire: token,
        startup_timer: timer,
        pending:
          Map.put(s.pending, token, %{
            command: :begin,
            accepted: false,
            deadline: s.startup_deadline,
            phase: s.phase,
            session: s.sid
          })
    }
    |> emit({:begin, token, s.startup_deadline})
  end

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
      packet(s, "close", s.session)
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
         facts[:containment_actual] == s.profile.containment do
      started =
        case facts[:lease] do
          %{started_at: at} when is_integer(at) -> at
          _ -> nil
        end

      s = forget_token(%{s | facts: facts, acquired: true, lease_start: started}, token)
      if s.phase == :closing, do: cleanup(s), else: issue(s, :monitor, s.startup_deadline)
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

      {s.active, s.refreshing} != {nil, nil} ->
        reject(s, token, request, :busy)

      not valid_scope?(s, request, owner) ->
        reject(s, token, request, :stale_scope)

      s.packet != nil and s.packet["method"] != "renew" ->
        reject(s, token, request, :busy)

      true ->
        grant(s, owner, token, request, deadline)
    end
  end

  defp event(s, {:prepared, token, result}) do
    case s.pending[token] do
      %{command: :prepare} ->
        next = forget_token(s, token)

        if next.active && next.active.deadline > next.now && next.phase == :ready do
          prepared(next, result)
        else
          next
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

  defp event(s, {:local_opened, token, {:ok, bootstrap, pid}}) do
    if pending?(s, token) and s.phase == :starting do
      s = forget_token(s, token)

      carrier(
        %{s | local_phase: :binding, output: <<"PITL", bootstrap::binary>>},
        <<pid::32, bootstrap::binary>>,
        :bootstrap
      )
    else
      stale_or_fail(s, token)
    end
  end

  defp event(s, {:local_opened, token, _}), do: fail(forget_token(s, token), :local_channel_lost)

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

  defp event(%{local_phase: :binding, phase: :starting} = s, {:local, "bound"}),
    do: write(%{s | local_phase: :writing})

  defp event(%{phase: :starting, local_phase: phase} = s, {:local, "connected"})
       when phase in [:writing, :sealed],
       do: local_ready(s, :connected)

  defp event(%{local_phase: :ready, packet: packet} = s, {:local, bytes}) when not is_nil(packet),
    do: consume(s, bytes)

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

  defp event(%{owner: {_, monitor}} = s, {:down, monitor, _}), do: retire(s, :scope_owner_down)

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
      s.lease != nil and
        (s.packet != nil or s.lease.pending or MapSet.member?(s.reading, :stdout))

    case if(maintenance, do: :refresh, else: Authority.grant(s.now, deadline, s.lease)) do
      :ok ->
        prepare(%{s | active: caller}, request, owner)

      :refresh ->
        next = %{s | refreshing: caller}
        if maintenance, do: next, else: renew_native(next)

      {:error, error} ->
        finish_call(%{s | active: caller}, Outcome.rejected(request, error))
    end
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
          Map.put(next.session, "request", request)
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
    prior = if s.facts, do: Map.get(s.facts, :identity)

    is_map(identity) and identity[:id] == s.sid and
      (is_nil(prior) or
         Enum.all?(
           [:id, :incarnation, :namespace, :host, :attachment_epoch],
           &(Map.get(prior, &1) == Map.get(identity, &1))
         ))
  end

  defp same_custody?(_, _), do: false

  defp stale_or_fail(s, token) do
    if token in s.retired_tokens or s.phase == :closed, do: s, else: fail(s, :uncorrelated_effect)
  end

  defp observation(s, subscription, sequence, facts) do
    available = %{stdout: facts.stdout.next, stderr: facts.stderr.next}

    next =
      %{s | facts: facts, available: available, notice: nil}
      |> issue({:ack_monitor, subscription, sequence})
      |> drain(:stderr)
      |> drain(:stdout)

    cond do
      facts.final != nil and s.phase != :closing ->
        fail(next, :custody_terminated)

      s.phase == :starting and is_nil(s.session) and is_nil(s.packet) and is_nil(s.local_phase) ->
        open_channel(s, next, facts)

      true ->
        next
    end
  end

  defp open_channel(s, next, facts) do
    case Map.get(s.profile, :channel, :stdio) do
      :stdio ->
        packet(next, "hello", s.hello)

      channel when channel == :local or is_tuple(channel) ->
        {token, next} = fresh(next)

        %{
          next
          | local_phase: :opening,
            pending:
              Map.put(next.pending, token, %{
                command: :local_open,
                accepted: false,
                deadline: packet_deadline(s),
                phase: s.phase,
                session: s.sid
              })
        }
        |> emit({:local_open, token, channel, facts.os_pid})
    end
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

  defp result(s, :status, :status, facts), do: %{s | facts: facts}
  defp result(%{phase: :closing, packet: nil} = s, {:write, _, _, _}, _, _), do: s

  defp result(%{phase: :closing, packet: nil} = s, {op, _}, _, _)
       when op in [:await_write, :write_status], do: s

  defp result(s, {:write, id, offset, bytes}, :write, receipt),
    do: written(s, id, offset, byte_size(bytes), receipt)

  defp result(s, {op, id}, :write_receipt, receipt) when op in [:await_write, :write_status],
    do: written(s, id, s.offset, min(byte_size(s.output), 65_536), receipt)

  defp result(s, {:read, channel, cursor, _}, :read, read), do: read(s, channel, cursor, read)

  defp result(s, {:ack, channel, cursor}, :ack, %{channel: channel, cursor: cursor}),
    do: drain(%{s | reading: MapSet.delete(s.reading, channel)}, channel) |> maybe_release()

  defp result(%{local_phase: phase, phase: :starting} = s, :close_stdin, :close_stdin, :ok)
       when phase in [:writing, :connected],
       do: local_ready(s, :sealed)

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
      not live?(s) -> fail(s, :lease_expired)
      s.active != nil -> %{s | lease: %{lease | due: true}}
      true -> renew_guest(s)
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
         %{
           channel: channel,
           cursor: cursor,
           next_cursor: next,
           data: data,
           eof?: eof,
           gap: gap
         } = read
       )
       when is_integer(next) and is_binary(data) and is_boolean(eof) do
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

  defp read(s, _, _, _), do: fail(s, :invalid_stream_read)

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

  defp drain(s, channel) do
    expected = channel == :stdout and s.packet != nil

    if not MapSet.member?(s.eof, channel) and not MapSet.member?(s.reading, channel) and
         (s.available[channel] > s[channel] or expected) do
      issue(
        %{s | reading: MapSet.put(s.reading, channel)},
        {:read, channel, s[channel], 131_072},
        if(expected, do: packet_deadline(s), else: nil)
      )
    else
      s
    end
  end

  defp consume(%{phase: :closing, packet: nil} = s, _), do: s
  defp consume(%{packet: nil} = s, _), do: fail(s, :unsolicited_guest_frame)

  defp consume(s, bytes) do
    case Frame.feed(s.input, bytes, linked: is_nil(s.profile.ttl), request: s.packet) do
      {:ok, [], rest} ->
        %{s | input: rest}

      {:ok, [reply], ""} ->
        case GuestMessage.reply(reply, s.packet) do
          {:ok, body} -> terminal(%{s | input: ""}, body)
          _ -> fail(s, :invalid_guest_reply)
        end

      _ ->
        fail(s, :invalid_guest_frame)
    end
  end

  defp packet(s, method, body) do
    packet = GuestMessage.request(method, s.ids.packet, body)
    {token, s} = fresh(s)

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

  defp write(%{local_phase: :ready, output: bytes} = s) when bytes != "",
    do: carrier(s, bytes, :packet)

  defp write(%{local_phase: phase, output: ""} = s) when phase in [:writing, :connected],
    do: issue(s, :close_stdin, s.startup_deadline)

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

  defp local_ready(%{local_phase: phase} = s, event) do
    if {phase, event} in [{:connected, :sealed}, {:sealed, :connected}],
      do: packet(%{s | local_phase: :ready}, "hello", s.hello),
      else: %{s | local_phase: event}
  end

  defp terminal(%{phase: :starting, packet: %{"method" => "hello"}} = s, body) do
    keys =
      ~w(worker_id authority_epoch domain_epoch session_id incarnation_id release_id deployment_sha256 session_lifetime lease_ms max_frame_bytes capabilities)

    session_keys = ~w(worker_id authority_epoch domain_epoch session_id incarnation_id)

    valid =
      Enum.sort(Map.keys(body)) == Enum.sort(keys) and
        Enum.all?(
          ~w(worker_id authority_epoch domain_epoch release_id deployment_sha256 session_lifetime),
          &(body[&1] == s.hello[&1])
        ) and
        Enum.all?(~w(session_id incarnation_id), &id?(body[&1])) and
        body["lease_ms"] == s.profile.ttl and body["max_frame_bytes"] == 8_388_608 and
        body["capabilities"] ==
          GuestMessage.value(Map.new(~w(copied scoped_buffer serial), &{&1, true}))

    if valid and s.now < s.startup_deadline do
      next = cancel(s, s.startup_timer)

      next = %{
        next
        | phase: :ready,
          session: Map.take(body, session_keys),
          packet: nil,
          startup_timer: nil
      }

      next = arm(next, lease_started(s))
      maybe_release(next)
    else
      fail(s, :invalid_hello)
    end
  end

  defp terminal(%{packet: %{"method" => "renew", "body" => request}} = s, body) do
    if live?(s) and body == Map.put(request, "lease_ms", s.profile.ttl) do
      arm(%{s | packet: nil}, s.lease.sent_at) |> maybe_release()
    else
      fail(s, :invalid_renewal)
    end
  end

  defp terminal(%{phase: :closing, packet: %{"method" => "close"}} = s, body) do
    if body == Map.put(s.session, "closing", true) do
      next = %{s | packet: nil}

      if s.local_phase do
        # Receiving the close reply transfers channel closure to the controller.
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
      if Map.delete(body, "outcome") == s.session,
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

    next = %{s | last_outcome: receipt, packet: nil}

    action =
      if active.operation.namespace == "snakepit.resource" and
           active.operation.name == "open_scope", do: :open_scope, else: :invoke

    cond do
      s.now >= active.deadline or not live?(s) or s.phase != :ready ->
        finish_call(next, outcome, :late_terminal) |> Map.put(:last_outcome, receipt)

      MapSet.member?(s.eof, :stdout) ->
        delivery =
          if Authority.publication?(action, outcome),
            do: Outcome.unknown(active.request, :resource_delivery_unknown),
            else: outcome

        finish_call(next, delivery, :guest_eof) |> Map.put(:last_outcome, receipt)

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
         %{scope: nil},
         %{scope: nil, operation: %Operation{namespace: "snakepit.resource", name: "open_scope"}},
         _
       ),
       do: true

  defp valid_scope?(%{scope: scope, owner: {owner, _}}, %{scope: scope}, owner)
       when not is_nil(scope), do: true

  defp valid_scope?(_, _, _), do: false

  defp prepare(s, %{operation: %Invocation{}} = request, _) do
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
      is_list(handles) and length(handles) <= 32 and
        Enum.all?(handles, fn h ->
          match?(%Handle{}, h) and Handle.valid_for?(h, s.scope) and s.handles[h.id] == h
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
    request = GuestMessage.invocation(active.request, op, active.deadline - s.now)
    packet(%{s | active: active}, "invoke", Map.put(s.session, "request", request))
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
        {:ok, %{next | scope: scope, owner: {owner, monitor}}}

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

  defp publish(
         %{owner: {_, monitor}} = s,
         _,
         %Operation{namespace: "snakepit.resource", name: "close_scope"},
         _,
         %{error: nil, value: nil}
       ),
       do: {:ok, %{unwatch(s, monitor) | handles: %{}, scope: nil, owner: nil}}

  defp publish(s, _, %Operation{namespace: "snakepit.resource"}, _, %{error: error})
       when not is_nil(error),
       do: {:ok, s}

  defp publish(_, _, %Operation{namespace: "snakepit.resource"}, _, _), do: :error

  defp publish(s, _, operation, definition, %{error: error}) when not is_nil(error) do
    {:ok, drop_consumed(s, operation, definition)}
  end

  defp publish(s, _, operation, definition, %{value: %Handle{} = handle}) do
    s = drop_consumed(s, operation, definition)

    if Handle.valid_for?(handle, s.scope) and map_size(s.handles) < 32 and
         not Map.has_key?(s.handles, handle.id),
       do: {:ok, %{s | handles: Map.put(s.handles, handle.id, handle)}},
       else: :error
  end

  defp publish(s, _, operation, definition, %{value: value}) do
    s = drop_consumed(s, operation, definition)
    if Authority.contains_handle?(value), do: :error, else: {:ok, s}
  end

  defp drop_consumed(s, operation, definition) do
    {:ok, ids} = Authority.consumed_ids(operation, definition)
    %{s | handles: Map.drop(s.handles, ids)}
  end

  defp live?(%{lease: nil}), do: true
  defp live?(s), do: s.now < s.lease.until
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

  defp renew_native(s), do: s

  defp renew_guest(s),
    do: packet(s, "renew", Map.put(s.session, "renewal_seq", Integer.to_string(s.lease.seq)))

  defp packet_deadline(%{active: active}) when not is_nil(active), do: active.deadline
  defp packet_deadline(%{phase: :closing} = s), do: cleanup_at(s)
  defp packet_deadline(%{lease: lease}) when not is_nil(lease), do: lease.until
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
        if pending.command in [:prepare, :encode] or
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

  defp finish_call(s, outcome, retirement \\ nil)
  defp finish_call(%{active: nil} = s, _, _), do: s

  defp finish_call(s, outcome, retirement) do
    caller = s.active
    next = %{clear_active(s) | packet: nil, output: "", last_outcome: outcome}
    next = deliver(next, caller.token, outcome)
    if retirement, do: retire(next, retirement), else: complete(next)
  end

  defp deliver(s, token, outcome),
    do: emit(%{s | returning: token}, {:deliver, token, outcome})

  defp return_to_caller(%{returning: nil} = s), do: s

  defp return_to_caller(s),
    do: emit(%{s | returning: nil}, {:call_return, s.returning})

  defp complete(s) do
    next = %{clear_active(s) | packet: nil, output: ""}
    if next.lease && next.lease.due, do: renew_guest(next), else: maybe_release(next)
  end

  defp io_settled?(s),
    do:
      s.packet == nil and s.active == nil and MapSet.size(s.reading) == 0 and
        is_nil(s.carrier) and (is_nil(s.lease) or not s.lease.pending)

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

      cleared = clear_active(next)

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
    s = settle_waiters(s, :endpoint_lost)
    s = s |> cancel(s.startup_timer) |> cancel(if(s.cleanup_timer, do: elem(s.cleanup_timer, 0)))
    s = if s.lease, do: s |> cancel(s.lease.expiry) |> cancel(s.lease.renew_timer), else: s
    s = if s.owner, do: unwatch(s, elem(s.owner, 1)), else: s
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
        scope: nil,
        owner: nil,
        packet: nil,
        pending: %{},
        carrier: nil
    }
  end

  defp id?(value),
    do:
      is_binary(value) and byte_size(value) == 32 and value != String.duplicate("0", 32) and
        Regex.match?(~r/\A[0-9a-f]{32}\z/, value)
end
