defmodule Snakepit.Sub.Binding do
  @moduledoc "VM-bound guest custody, retaining the original session through terminal proof."
  @behaviour Snakepit.Custody
  alias Snakepit.Core.Error
  alias Snakepit.Custody
  alias Snakepit.Sub.Protocol
  alias Snakepit.Worker.Guest
  alias Sub.Channel
  @native_lease_observer Application.compile_env(:snakepit_sub, :native_lease_observer, false)

  def launch(profile, settings) when settings == %{} do
    profile =
      Map.merge(profile, %{
        provider: __MODULE__,
        containment: Channel.containment(),
        ttl: nil,
        route: :local,
        guest_ttl: nil
      })

    Guest.start_link(profile, __MODULE__)
  end

  def launch(
        profile,
        %{
          client: %SubAgent{} = client,
          namespace: <<_::128>> = namespace,
          profile: remote_profile,
          containment: containment
        } = settings
      ) do
    if namespace != <<0::128>> and SubAgent.host?(client.host) and SubAgent.route?(client.route) and
         is_binary(remote_profile) and Map.has_key?(client.route.profiles, remote_profile) and
         containment in [:group, :strong] and
         Map.keys(settings) -- [:client, :namespace, :profile, :containment, :guest_ttl_ms] == [] and
         Map.get(settings, :guest_ttl_ms, 30_000) in 3000..300_000 do
      profile =
        Map.merge(profile, %{
          provider: __MODULE__,
          containment: containment,
          ttl: nil,
          route: settings,
          guest_ttl: Map.get(settings, :guest_ttl_ms, 30_000)
        })

      Guest.start_link(profile, __MODULE__)
    else
      {:error, Error.new(:invalid_custody)}
    end
  end

  def launch(_, _), do: {:error, Error.new(:invalid_custody)}

  @impl true
  def begin(profile, sid, deadline, token) do
    state = %{
      profile: profile,
      sid: sid,
      acquire: token,
      ticket: nil,
      channel: nil,
      identity: nil,
      original_handle: nil,
      facts: nil,
      commands: %{},
      subscription: nil,
      final: nil,
      stopping: false,
      stop: nil,
      deadline: deadline,
      retirement: nil
    }

    state = Map.put(state, :native_observer_key, observe_native(profile, sid))

    opts = [
      session_id: sid,
      owner: self(),
      owner_death: :terminate,
      containment: profile.containment,
      bootstrap: Map.fetch!(profile, :bootstrap),
      stdin: if(Map.get(profile, :interaction, :managed) == :managed, do: :pipe, else: :closed),
      stdout:
        if(Map.get(profile, :interaction, :managed) == :custody_only,
          do: :discard,
          else: :capture
        ),
      stderr:
        if(Map.get(profile, :interaction, :managed) == :custody_only,
          do: :discard,
          else: :capture
        ),
      output: %{bytes: 524_288, overflow: :block, retention_ms: 10_000},
      deadline: deadline
    ]

    result =
      case profile.route do
        :local ->
          Sub.spawn_async(
            profile.exe,
            profile.argv,
            opts ++ [env_mode: :replace, env: Channel.environment(profile)]
          )

        remote ->
          SubRemote.spawn_async(
            remote.client,
            remote.namespace,
            remote.profile,
            profile.argv,
            opts
          )
      end

    case result do
      {:ok, ticket} -> {%{state | ticket: ticket}, [{:accepted, token}]}
      {:error, error} -> failed(state, token, error, :not_applied)
    end
  end

  @impl true
  def command(%{channel: nil} = state, token, op, deadline, _trace) when op in [:kill, :cancel],
    do: {%{state | stopping: true, stop: {token, op, deadline}}, [{:accepted, token}]}

  def command(state, token, {:retire, final}, deadline, trace) do
    if state.final == final and final[:cleanup] == {:confirmed, state.profile.containment} do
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

  defp submit(%{channel: nil} = state, token, _, _, _, _),
    do: failed(state, token, :custody_unavailable, :not_applied)

  defp submit(state, token, command, deadline, trace, purpose) do
    {native, tag} = Protocol.channel_command(command)

    result =
      with {:ok, context} <- Protocol.trace_context(trace),
           do: Channel.submit(state.channel, native, deadline, context)

    case result do
      {:ok, channel} ->
        next = %{
          state
          | channel: channel,
            commands: Map.put(state.commands, tag, {token, command, purpose, deadline})
        }

        {next, [{:accepted, token}]}

      {:error, error} ->
        failed(state, token, error, :not_applied)

      {:lost, _, channel} ->
        Protocol.lost(%{state | channel: channel}, :custody_lost)
    end
  end

  @impl true
  def message(%{ticket: ticket} = state, {:sub_reply, ticket, result}) when not is_nil(ticket) do
    case result do
      {:ok, handle} ->
        attach(%{state | ticket: nil}, handle, nil)

      {:error, error} ->
        case lookup_original(state) do
          {:ok, handle} -> attach(%{state | ticket: nil}, handle, error)
          _ -> failed(%{state | ticket: nil}, state.acquire, error, Protocol.effect(error))
        end
    end
  end

  def message(%{channel: channel} = state, {:sub_reply, _, _} = message)
      when not is_nil(channel) do
    case Channel.receive_reply(channel, message) do
      {:ok, tag, result, next} -> completed(%{state | channel: next}, tag, result)
      {:lost, _, next} -> Protocol.lost(%{state | channel: next}, :custody_lost)
      :unmatched -> :unmatched
    end
  end

  def message(state, {:sub, subscription, sid, sequence, %{snapshot: snapshot}})
      when sid == state.sid do
    case Protocol.facts(snapshot, state.identity, Map.get(state.profile, :interaction, :managed)) do
      {:ok, facts} -> {%{state | facts: facts}, [{:observation, subscription, sequence, facts}]}
      _ -> Protocol.lost(state, :invalid_custody_observation)
    end
  end

  def message(%{channel: channel} = state, {:DOWN, _, :process, _, _} = message)
      when not is_nil(channel) do
    case Channel.handle_down(channel, message) do
      {:lost, _, next} -> Protocol.lost(%{state | channel: next}, :custody_lost)
      :unmatched -> :unmatched
    end
  end

  def message(_, _), do: :unmatched

  defp attach(state, handle, startup_error) do
    case Channel.bind(handle, Sub) do
      {:ok, channel} ->
        next = %{
          state
          | channel: channel,
            identity: Protocol.identity(handle),
            original_handle: handle
        }

        purpose = {:acquire, startup_error}
        submit(next, state.acquire, :status, cleanup_deadline(state), nil, purpose)

      {:error, error} ->
        failed(state, state.acquire, error, :possible)
    end
  end

  defp completed(state, tag, result) do
    case Map.pop(state.commands, tag) do
      {nil, _} ->
        Protocol.lost(state, :uncorrelated_custody_reply)

      {{token, command, purpose, deadline}, remaining} ->
        next = %{state | commands: remaining}
        completion(next, token, command, purpose, deadline, result)
    end
  end

  defp completion(state, token, _, {:acquire, error}, _, {:ok, status}) do
    state = seal_original(state, status)

    case Protocol.facts(status, state.identity, Map.get(state.profile, :interaction, :managed)) do
      {:ok, facts} ->
        next = %{state | facts: facts}

        events =
          if is_nil(error) and facts.phase == :running and facts.freshness == :authoritative,
            do: [{:acquired, token, facts}],
            else: [
              {:failed, token,
               Protocol.failure(error || :startup_failed, :possible, [], state.identity)}
            ]

        if state.stop do
          {stop_token, op, at} = state.stop
          {updated, stop_events} = submit(%{next | stop: nil}, stop_token, op, at, nil, op)
          {updated, events ++ stop_events}
        else
          {next, events}
        end

      _ ->
        Protocol.lost(state, :invalid_custody_observation)
    end
  end

  defp completion(state, token, _, :retire_monitor, deadline, :ok),
    do: submit(%{state | subscription: nil}, token, :forget, deadline, nil, :retire_forget)

  defp completion(%{retirement: {token, final}} = state, token, _, :retire_forget, _, :ok),
    do: {%{state | retirement: nil}, [{:retired, token, %{final: final, cleanup: final.cleanup}}]}

  defp completion(state, token, command, _, _, result) do
    case Protocol.complete(state, token, command, result) do
      {:error, error, effect} -> failed(state, token, error, effect)
      transition -> transition
    end
  end

  defp lookup_original(%{profile: %{route: :local}, sid: sid}), do: Sub.lookup(sid)

  defp lookup_original(%{profile: %{route: route}, sid: sid}),
    do: SubRemote.lookup(route.client, route.namespace, sid)

  defp cleanup_deadline(state),
    do: max(state.deadline, System.monotonic_time(:millisecond) + 5000)

  defp failed(state, token, error, effect),
    do: {state, [{:failed, token, Protocol.failure(error, effect, [token], state.identity)}]}

  defp seal_original(%{identity: %{custody_ref: _}} = state, _), do: state

  defp seal_original(state, status) do
    case SubCore.Observation.identity(state.original_handle, status) do
      {:ok, record} ->
        record =
          Map.new(record, fn {key, value} ->
            {Atom.to_string(key), if(is_atom(value), do: Atom.to_string(value), else: value)}
          end)

        %{state | identity: Custody.seal_identity(state.identity, "sub", record)}

      _ ->
        state
    end
  end

  @impl true
  def terminate(%{channel: channel} = state) do
    if channel, do: Channel.unbind(channel)

    if @native_lease_observer and state[:native_observer_key],
      do: :persistent_term.erase(state.native_observer_key)

    :ok
  end

  def terminate(_), do: :ok

  # Compiled only for the explicitly selected native qualification graph. This
  # observes Sub's native-control receipts; it cannot mint or renew a lease.
  defp observe_native(profile, sid) do
    if @native_lease_observer do
      case {:persistent_term.get({__MODULE__, :native_lease_observer, profile.id}, nil),
            profile.route} do
        {observer, %{namespace: namespace}} when is_pid(observer) ->
          key = {Sub.Runtime.Session, :native_lease_observer, namespace, sid}
          :persistent_term.put(key, observer)
          send(observer, {:snakepit_native_owner, profile.id, namespace, sid})
          key

        _ ->
          nil
      end
    end
  end
end
