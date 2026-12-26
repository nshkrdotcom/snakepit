defmodule Snakepit.Sub.Independent do
  @moduledoc """
  Asynchronous Independent custody. Persist exact intent before prepare.
  Reconciliation grants cleanup authority only, never a new execution context.
  """
  alias Snakepit.Core.Error
  alias Snakepit.Worker.Guest
  alias SubInd.Contract.RecoveryAnchor
  @behaviour Snakepit.Custody
  alias Snakepit.Custody
  alias Snakepit.Managed.Intent
  alias SubCore.Channel, as: Binding

  def launch(profile, custody) do
    if valid?(custody) and
         (custody.client.route == :local or Map.get(profile, :channel, :stdio) == :stdio) do
      p =
        Map.merge(profile, %{
          containment: custody.containment,
          ttl: Map.get(custody, :lease_ms, 30_000),
          hard_ms: 86_400_000,
          reserve_ms: Map.get(custody, :reserve_ms, 500),
          custody: custody,
          store: Intent,
          provider: __MODULE__
        })

      Guest.start_link(p, __MODULE__)
    else
      {:error, Error.new(:invalid_custody)}
    end
  end

  def reclaim(custody), do: reclaim(custody, Intent)

  defp id, do: :crypto.strong_rand_bytes(16)
  defp hex(b), do: Base.encode16(b, case: :lower)

  def valid?(
        %{
          client: %SubInd.Client{route: route},
          namespace: <<_::128>>,
          record: path,
          containment: scope
        } = c
      ) do
    is_binary(path) and Path.type(path) == :absolute and
      Map.keys(c) --
        [:client, :namespace, :record, :containment, :profile, :lease_ms, :reserve_ms] == [] and
      is_integer(Map.get(c, :lease_ms, 30_000)) and Map.get(c, :lease_ms, 30_000) in 3000..300_000 and
      is_integer(Map.get(c, :reserve_ms, 500)) and
      Map.get(c, :reserve_ms, 500) in 1..(Map.get(c, :lease_ms, 30_000) - 1) and
      route?(c, route, scope)
  end

  def valid?(_), do: false

  defp route?(c, route, scope) do
    if route == :local do
      scope == Binding.containment() and not Map.has_key?(c, :profile)
    else
      scope in [:strong, :group] and is_map(route) and is_map(Map.get(route, :profiles)) and
        Map.has_key?(route.profiles, c[:profile])
    end
  end

  @impl true
  def begin(profile, sid, deadline, token) do
    profile = Map.put(profile, :session, sid)

    state = %{
      profile: profile,
      sid: sid,
      acquire: token,
      ticket: nil,
      channel: nil,
      identity: nil,
      facts: nil,
      commands: %{},
      subscription: nil,
      final: nil,
      stopping: false,
      stop: nil,
      deadline: deadline,
      retirement: nil,
      phase: :plan,
      prepared?: false,
      anchor: nil,
      bytes: nil,
      claim: nil,
      record: nil,
      sent_at: nil
    }

    case start(profile, deadline) do
      {:pending, ticket, _} -> {%{state | ticket: ticket}, [{:accepted, token}]}
      {:error, error} -> failed(state, token, error, :not_applied)
    end
  end

  @impl true
  def command(%{channel: nil} = state, token, op, deadline, _trace) when op in [:kill, :cancel],
    do: {%{state | stopping: true, stop: {token, op, deadline}}, [{:accepted, token}]}

  def command(state, token, {:retire, final}, deadline, trace) do
    if state.final == final and final[:cleanup] == {:confirmed, state.profile.containment} and
         state.profile.store.confirm(
           state.profile.custody.record,
           hex(state.sid),
           state.profile.containment
         ) == :ok do
      next = %{state | retirement: {token, final}}

      if state.subscription,
        do:
          submit(next, token, {:demonitor, state.subscription}, deadline, trace, :retire_monitor),
        else: submit(next, token, :forget, deadline, trace, :retire_forget)
    else
      failed(state, token, :cleanup_unconfirmed, :not_applied)
    end
  end

  def command(state, token, command, deadline, trace),
    do: submit(state, token, command, deadline, trace, command)

  defp native({:write, id, offset, bytes}),
    do: {:write, bytes, [op_id: id, expected_offset: offset]}

  defp native(command), do: command
  defp tag({:write, id, offset, bytes}), do: {:write, id, offset, byte_size(bytes)}
  defp tag({:start, _}), do: :start
  defp tag(command), do: command

  defp submit(%{channel: nil} = state, token, _, _, _, _),
    do: failed(state, token, :custody_unavailable, :not_applied)

  defp submit(state, token, command, deadline, trace, purpose) do
    result =
      with {:ok, context} <- Custody.trace_context(trace),
           do: Binding.submit(state.channel, native(command), deadline, context)

    case result do
      {:ok, channel} ->
        next = %{
          state
          | channel: channel,
            commands: Map.put(state.commands, tag(command), {token, command, purpose, deadline})
        }

        {next, [{:accepted, token}]}

      {:error, error} ->
        failed(state, token, error, :not_applied)

      {:lost, _, channel} ->
        lost(%{state | channel: channel}, :custody_lost)
    end
  end

  @impl true
  def message(%{ticket: ticket} = state, {:sub_reply, ticket, result}) when not is_nil(ticket),
    do: advance(%{state | ticket: nil}, result)

  def message(%{channel: channel} = state, {:sub_reply, _, _} = message)
      when not is_nil(channel) do
    case Binding.receive_reply(channel, message) do
      {:ok, tag, result, next} -> completed(%{state | channel: next}, tag, result)
      {:lost, _, next} -> lost(%{state | channel: next}, :custody_lost)
      :unmatched -> :unmatched
    end
  end

  def message(state, {:sub, subscription, sid, sequence, %{snapshot: snapshot}})
      when sid == state.sid do
    case Custody.facts(snapshot, state.identity) do
      {:ok, facts} -> {%{state | facts: facts}, [{:observation, subscription, sequence, facts}]}
      _ -> lost(state, :invalid_custody_observation)
    end
  end

  def message(%{channel: channel} = state, {:DOWN, _, :process, _, _} = message)
      when not is_nil(channel) do
    case Binding.handle_down(channel, message) do
      {:lost, _, next} -> lost(%{state | channel: next}, :custody_lost)
      :unmatched -> :unmatched
    end
  end

  def message(_, _), do: :unmatched

  defp advance(%{phase: :plan, stopping: true} = state, _),
    do: failed(state, state.acquire, :startup_cancelled, :not_applied)

  defp advance(%{phase: :plan} = state, {:ok, %{handle: %{id: sid}} = anchor, bytes})
       when sid == state.sid do
    p = state.profile
    claim = id()

    record = %{
      "anchor" => RecoveryAnchor.portable(anchor),
      "raw" => Base.encode64(bytes),
      "claim" => hex(claim),
      "ttl" => anchor.lease_ms,
      "containment" => Atom.to_string(p.containment),
      "deployment" => p.digest,
      "release" => p.release
    }

    if RecoveryAnchor.matches?(anchor, bytes) do
      case p.store.reserve(p.custody.record, record) do
        :ok ->
          next = %{
            state
            | anchor: anchor,
              bytes: bytes,
              claim: claim,
              record: record,
              identity: Custody.identity(anchor.handle)
          }

          management(next, :prepare, {:prepare, anchor, bytes}, state.deadline, [])

        error ->
          failed(state, state.acquire, error, :not_applied)
      end
    else
      failed(state, state.acquire, :invalid_recovery_anchor, :not_applied)
    end
  end

  defp advance(%{phase: :prepare, anchor: anchor} = state, {:ok, anchor}),
    do:
      management(
        %{state | prepared?: true},
        :connect,
        {:connect, anchor},
        progress_deadline(state),
        attach_id: state.claim
      )

  defp advance(%{phase: :connect, anchor: %{handle: handle}} = state, {:ok, handle}) do
    case Binding.bind(handle, SubInd) do
      {:ok, channel} ->
        next = %{state | channel: channel, phase: :start}

        if state.stopping do
          {token, op, deadline} = state.stop
          {next, events} = submit(%{next | stop: nil}, token, op, deadline, nil, op)

          {next,
           [
             {:failed, state.acquire,
              Custody.failure(:startup_cancelled, :possible, [], state.identity)}
             | events
           ]}
        else
          sent = System.monotonic_time(:millisecond)

          submit(
            %{next | sent_at: sent},
            state.acquire,
            {:start, state.bytes},
            state.deadline,
            nil,
            :acquire_start
          )
        end

      {:error, error} ->
        failed(state, state.acquire, error, :possible)
    end
  end

  defp advance(%{phase: :plan} = state, {:error, error}),
    do: failed(state, state.acquire, error, :not_applied)

  defp advance(
         %{
           phase: :prepare,
           anchor: %{handle: %{id: sid, namespace: ns, incarnation: gen}, operation_id: op}
         } = state,
         {:error,
          %{
            code: :invalid_spec,
            stage: stage,
            retry: :never,
            session_id: sid,
            operation_id: op,
            detail: %{
              effect: :not_reserved_by_attempt,
              reason: "invalid_endpoint",
              namespace: ns,
              incarnation: gen
            }
          } = error}
       )
       when stage in [:bootstrap, :agent],
       do: failed(state, state.acquire, error, :not_applied)

  defp advance(state, {:error, error}),
    do: failed(state, state.acquire, error, Custody.effect(error))

  defp advance(state, _), do: failed(state, state.acquire, :invalid_acquisition_reply, :possible)

  defp management(state, phase, command, deadline, opts) do
    case SubInd.submit(state.profile.custody.client, command, [deadline: deadline] ++ opts) do
      {:ok, ticket} ->
        {%{state | ticket: ticket, phase: phase}, []}

      {:error, error} ->
        failed(state, state.acquire, error, Custody.effect(error))
    end
  end

  defp progress_deadline(%{stopping: true, stop: {_, _, at}}), do: at
  defp progress_deadline(state), do: state.deadline

  defp completed(state, tag, result) do
    case Map.pop(state.commands, tag) do
      {nil, _} ->
        lost(state, :uncorrelated_custody_reply)

      {{token, command, purpose, deadline}, remaining} ->
        next = %{state | commands: remaining}
        completion(next, token, command, purpose, deadline, result)
    end
  end

  defp completion(state, token, _, :acquire_start, deadline, {:error, _}),
    do:
      submit(
        state,
        token,
        :reconcile_start,
        max(deadline, System.monotonic_time(:millisecond) + 5000),
        nil,
        :acquire_status
      )

  defp completion(state, token, _, purpose, _, {:ok, status})
       when purpose in [:acquire_start, :acquire_status] do
    case Custody.facts(status, state.identity) do
      {:ok, %{phase: :running, freshness: :authoritative} = facts} ->
        facts = %{
          facts
          | lease: %{state: facts.lease, started_at: state.sent_at, ttl_ms: state.profile.ttl}
        }

        {%{state | facts: facts}, [{:acquired, token, facts}]}

      {:ok, facts} ->
        failed(%{state | facts: facts}, token, :startup_failed, :possible)

      _ ->
        lost(state, :invalid_custody_observation)
    end
  end

  defp completion(state, token, _, :retire_monitor, deadline, :ok),
    do: submit(%{state | subscription: nil}, token, :forget, deadline, nil, :retire_forget)

  defp completion(%{retirement: {token, final}} = state, token, _, :retire_forget, _, :ok) do
    case state.profile.store.retire(state.profile.custody.record, hex(state.sid)) do
      :ok ->
        {%{state | retirement: nil}, [{:retired, token, %{final: final, cleanup: final.cleanup}}]}

      error ->
        failed(state, token, error, :applied)
    end
  end

  defp completion(state, token, command, _, _, result) do
    case Custody.result(command, result, state.facts || %{identity: state.identity}) do
      {:ok, kind, value} ->
        next =
          case kind do
            :monitor -> %{state | subscription: value.subscription}
            :final -> %{state | final: value}
            :status -> %{state | facts: value}
            _ -> state
          end

        {next, [{:result, token, kind, value}]}

      {:error, error} ->
        failed(state, token, error, Custody.effect(error))

      _ ->
        failed(state, token, :invalid_custody_reply, :possible)
    end
  end

  defp failed(state, token, error, effect) do
    # A failed later command cannot erase an earlier accepted prepare.
    effect = if token == state.acquire and state.prepared?, do: :possible, else: effect

    {effect, error} =
      if token == state.acquire and effect == :not_applied and state.record do
        case state.profile.store.discard_unstarted(state.profile.custody.record, state.record) do
          :ok -> {effect, error}
          _ -> {:possible, :intent_retirement_failed}
        end
      else
        {effect, error}
      end

    {state, [{:failed, token, Custody.failure(error, effect, [token], state.identity)}]}
  end

  defp lost(state, error),
    do:
      {state,
       [
         {:lost,
          Custody.failure(
            error,
            :possible,
            Enum.map(state.commands, fn {_, {t, _, _, _}} -> t end),
            state.identity
          )}
       ]}

  @impl true
  def terminate(%{channel: channel}) when not is_nil(channel) do
    Binding.unbind(channel)
    :ok
  end

  def terminate(_), do: :ok

  defp start(%{custody: c, session: sid, exe: exe, argv: args, ttl: ttl} = p, at) do
    opts = [
      session_id: sid,
      operation_id: id(),
      deadline: at,
      deadline_ms: p.hard_ms,
      drain_timeout_ms: 2000,
      containment: c.containment,
      detach_policy: :terminate_on_lease_expiry,
      lease_ms: ttl,
      stdout: :capture,
      stderr: :capture,
      output: %{bytes: 524_288, overflow: :block, retention_ms: 30_000}
    ]

    {program, opts} =
      if c.client.route == :local do
        {exe, [stdin: :pipe, env_mode: :replace, env: Binding.environment(p)] ++ opts}
      else
        {{:profile, c.profile}, opts}
      end

    with {:ok, t} <- SubInd.submit(c.client, {:plan, c.namespace, program, args}, opts),
         do: {:pending, t, {:plan, p}}
  end

  def reclaim(c, store) do
    with true <- valid?(c),
         {:ok, r} <- store.load(c.record),
         {:ok, a} <- Intent.anchor(r),
         true <- a.handle.namespace == c.namespace and a.handle.host == c.client.host,
         true <- Atom.to_string(c.containment) == r["containment"],
         true <- RecoveryAnchor.matches?(a, Base.decode64!(r["raw"])),
         true <- a.profile_id == Map.get(c, :profile, "local-explicit"),
         {:ok, observation} <- observation(c, a, r) do
      reconcile(c, store, a, r, observation)
    else
      {:error, _} = e -> e
      _ -> {:error, :unverified_intent}
    end
  rescue
    _ -> {:error, :unverified_intent}
  end

  defp observation(c, a, _), do: SubInd.inspect(c.client, c.namespace, a.handle.id)

  defp reconcile(c, store, a, r, %{
         "anchor" => nil,
         "attachment_epoch" => nil,
         "attach_id" => nil,
         "record" => %{
           "phase" => phase,
           "locked" => false,
           "session" => sid,
           "incarnation" => generation,
           "scope" => scope
         }
       })
       when phase in ["never_started", "settled"] do
    with true <- sid == hex(a.handle.id) and generation == hex(a.handle.incarnation),
         true <- scope == Atom.to_string(c.containment),
         :ok <- terminal_intent(store, c.record, sid, c.containment, phase, r),
         {:ok, _} <-
           SubInd.reclaim(c.client, c.namespace, a.handle.id, a.handle.incarnation,
             operation_id: a.operation_id,
             reason: "guest terminal cleanup"
           ),
         :ok <- retire_terminal(store, c.record, sid, phase, r) do
      {:ok,
       %{
         cleanup:
           if(phase == "never_started", do: :not_started, else: {:confirmed, c.containment}),
         containment_actual: c.containment
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :unverified_intent}
    end
  end

  defp reconcile(c, store, a, r, observation) do
    anchor = r["anchor"]

    with %{"attachment_epoch" => epoch, "anchor" => ^anchor} when is_binary(epoch) <- observation,
         {:ok, h} <-
           SubInd.reconnect(c.client, a,
             attach_id: id(),
             expected_epoch: String.to_integer(epoch)
           ) do
      try do
        with {:ok, ref} <- SubInd.bind(h),
             {:ok, %{containment_actual: scope, freshness: :authoritative} = status}
             when scope == c.containment <- command(ref, :reconcile_start),
             :ok <- stop_original(ref, status),
             {:ok, %{cleanup: {:confirmed, ^scope}, containment_actual: ^scope} = proof} <-
               command(ref, {:wait, :final}),
             :ok <- store.confirm(c.record, hex(h.id), scope),
             :ok <- command(ref, :forget),
             :ok <- store.retire(c.record, hex(h.id)) do
          {:ok, proof}
        else
          {:error, _} = e -> e
          _ -> {:error, :cleanup_unconfirmed}
        end
      after
        SubInd.disconnect(h)
      end
    else
      {:error, _} = e -> e
      _ -> {:error, :unverified_intent}
    end
  rescue
    _ -> {:error, :unverified_intent}
  end

  defp terminal_intent(_, _, _, _, "never_started", record) do
    if Map.has_key?(record, "confirmed"), do: {:error, :unverified_intent}, else: :ok
  end

  defp terminal_intent(store, path, sid, scope, "settled", _), do: store.confirm(path, sid, scope)

  defp retire_terminal(store, path, _, "never_started", record),
    do: store.discard_unstarted(path, record)

  defp retire_terminal(store, path, sid, "settled", _), do: store.retire(path, sid)

  defp command(ref, op) do
    with {:ok, ticket} <- SubInd.submit(ref, op, timeout: 10_000),
         do: SubInd.await(ticket, 10_000)
  end

  defp stop_original(_, %{final: final}) when not is_nil(final), do: :ok

  defp stop_original(ref, _) do
    # Only the authoritative final can discharge the slot, even if a kill
    # raced exit or its receipt was lost.
    command(ref, :kill)
    :ok
  end
end
