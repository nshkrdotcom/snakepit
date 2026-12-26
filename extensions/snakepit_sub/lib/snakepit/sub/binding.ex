defmodule Snakepit.Sub.Binding do
  @moduledoc "VM-bound guest custody, retaining the original session through terminal proof."
  @behaviour Snakepit.Custody
  alias Snakepit.Core.Error
  alias Snakepit.Custody
  alias Snakepit.Worker.Guest
  alias SubCore.Channel

  def launch(profile, settings) when settings == %{} do
    profile =
      Map.merge(profile, %{provider: __MODULE__, containment: Channel.containment(), ttl: nil})

    Guest.start_link(profile, __MODULE__)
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
      facts: nil,
      commands: %{},
      subscription: nil,
      final: nil,
      stopping: false,
      stop: nil,
      deadline: deadline,
      retirement: nil
    }

    case Sub.spawn_async(profile.exe, profile.argv,
           session_id: sid,
           owner: self(),
           owner_death: :terminate,
           containment: profile.containment,
           env_mode: :replace,
           env: Channel.environment(profile),
           stdin: :pipe,
           stdout: :capture,
           stderr: :capture,
           output: %{bytes: 524_288, overflow: :block, retention_ms: 10_000},
           deadline: deadline
         ) do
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

  defp native({:write, id, offset, bytes}),
    do: {:write, bytes, [op_id: id, expected_offset: offset]}

  defp native(command), do: command
  defp tag({:write, id, offset, bytes}), do: {:write, id, offset, byte_size(bytes)}
  defp tag(command), do: command

  defp submit(%{channel: nil} = state, token, _, _, _, _),
    do: failed(state, token, :custody_unavailable, :not_applied)

  defp submit(state, token, command, deadline, trace, purpose) do
    result =
      with {:ok, context} <- Custody.trace_context(trace),
           do: Channel.submit(state.channel, native(command), deadline, context)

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
  def message(%{ticket: ticket} = state, {:sub_reply, ticket, result}) when not is_nil(ticket) do
    case result do
      {:ok, handle} ->
        attach(%{state | ticket: nil}, handle, nil)

      {:error, error} ->
        case Sub.lookup(state.sid) do
          {:ok, handle} -> attach(%{state | ticket: nil}, handle, error)
          _ -> failed(%{state | ticket: nil}, state.acquire, error, Custody.effect(error))
        end
    end
  end

  def message(%{channel: channel} = state, {:sub_reply, _, _} = message)
      when not is_nil(channel) do
    case Channel.receive_reply(channel, message) do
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
    case Channel.handle_down(channel, message) do
      {:lost, _, next} -> lost(%{state | channel: next}, :custody_lost)
      :unmatched -> :unmatched
    end
  end

  def message(_, _), do: :unmatched

  defp attach(state, handle, startup_error) do
    case Channel.bind(handle, Sub) do
      {:ok, channel} ->
        next = %{state | channel: channel, identity: Custody.identity(handle)}
        purpose = {:acquire, startup_error}
        submit(next, state.acquire, :status, cleanup_deadline(state), nil, purpose)

      {:error, error} ->
        failed(state, state.acquire, error, :possible)
    end
  end

  defp completed(state, tag, result) do
    case Map.pop(state.commands, tag) do
      {nil, _} ->
        lost(state, :uncorrelated_custody_reply)

      {{token, command, purpose, deadline}, remaining} ->
        next = %{state | commands: remaining}
        completion(next, token, command, purpose, deadline, result)
    end
  end

  defp completion(state, token, _, {:acquire, error}, _, {:ok, status}) do
    case Custody.facts(status, state.identity) do
      {:ok, facts} ->
        next = %{state | facts: facts}

        events =
          if is_nil(error) and facts.phase == :running and facts.freshness == :authoritative,
            do: [{:acquired, token, facts}],
            else: [
              {:failed, token,
               Custody.failure(error || :startup_failed, :possible, [], state.identity)}
            ]

        if state.stop do
          {stop_token, op, at} = state.stop
          {updated, stop_events} = submit(%{next | stop: nil}, stop_token, op, at, nil, op)
          {updated, events ++ stop_events}
        else
          {next, events}
        end

      _ ->
        lost(state, :invalid_custody_observation)
    end
  end

  defp completion(state, token, _, :retire_monitor, deadline, :ok),
    do: submit(%{state | subscription: nil}, token, :forget, deadline, nil, :retire_forget)

  defp completion(%{retirement: {token, final}} = state, token, _, :retire_forget, _, :ok),
    do: {%{state | retirement: nil}, [{:retired, token, %{final: final, cleanup: final.cleanup}}]}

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

  defp cleanup_deadline(state),
    do: max(state.deadline, System.monotonic_time(:millisecond) + 5000)

  defp failed(state, token, error, effect),
    do: {state, [{:failed, token, Custody.failure(error, effect, [token], state.identity)}]}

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
    Channel.unbind(channel)
    :ok
  end

  def terminate(_), do: :ok
end
