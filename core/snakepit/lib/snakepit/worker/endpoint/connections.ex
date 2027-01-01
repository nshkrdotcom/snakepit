defmodule Snakepit.Worker.Endpoint.Connections do
  @moduledoc false
  use GenServer

  # A host-prepared admission owner, not a second execution or cleanup authority.
  # It survives the Endpoint and its Task.Supervisor, and holds at most current
  # plus one retiring/unresolved Session. Only original Session retirement and
  # actual DOWN release a slot. An unobserved acquisition is never cancelled by
  # killing its waiter.
  defmodule Prepared do
    @moduledoc false
    @enforce_keys [:owner, :creator, :scope]
    defstruct @enforce_keys
  end

  def prepare(options) do
    if Keyword.get(options, :binding) == Snakepit.Binding.Guest or
         Keyword.has_key?(options, :connection_owner) do
      scope = {Keyword.get(options, :authority_id), Keyword.get(options, :id)}

      prepared =
        case Keyword.get(options, :connection_owner) do
          %Prepared{scope: ^scope} = prepared ->
            prepared

          nil ->
            {:ok, owner} = GenServer.start(__MODULE__, {self(), scope})
            %Prepared{owner: owner, creator: self(), scope: scope}

          _ ->
            raise ArgumentError, "original Endpoint connection scope differs"
        end

      Keyword.put(options, :connection_owner, prepared)
    else
      options
    end
  end

  def claim(nil, _), do: {:ok, nil}

  def claim(%Prepared{} = prepared, deadline) do
    with true <- Process.alive?(prepared.owner) and Process.alive?(prepared.creator),
         {:ok, token} <-
           call(
             prepared.owner,
             {:claim, self(), prepared.creator, prepared.scope, deadline},
             deadline
           ) do
      {:ok, %{owner: prepared.owner, token: token, endpoint: self(), creator: prepared.creator}}
    else
      _ -> {:error, :original_connection_generation_unresolved}
    end
  end

  def open(%{owner: owner, token: token, endpoint: endpoint}, options, deadline),
    do: call(owner, {:open, token, endpoint, options, deadline}, deadline)

  def retired(%{owner: owner, token: token}, physical, safe),
    do: send(owner, {:retired, token, self(), physical, safe})

  # Only Endpoint's already-authorized P3-D02 verifier result calls this. It
  # supplies no new evidence interpretation, store, transfer or eviction path.
  def reconciled(nil, _), do: :ok

  def reconciled(%{owner: owner, token: token}, connection) do
    GenServer.call(owner, {:reconciled, token, connection}, 1000)
  catch
    :exit, _ -> {:error, :original_connection_owner_unavailable}
  end

  def snapshot(%{owner: owner}), do: GenServer.call(owner, :snapshot)

  defp call(owner, message, deadline) do
    remaining = deadline - now()

    if remaining > 0,
      do: GenServer.call(owner, message, remaining),
      else: {:error, :original_connection_deadline}
  catch
    :exit, _ -> {:error, :original_connection_owner_unavailable}
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def init({creator, scope}),
    do:
      {:ok,
       %{
         scope: scope,
         creator: creator,
         creator_monitor: Process.monitor(creator),
         creator_down: false,
         endpoint: nil,
         sessions: %{}
       }}

  @impl true
  def handle_call(
        {:claim, endpoint, creator, scope, deadline},
        {endpoint, _},
        %{creator: creator, scope: scope} = state
      ) do
    live =
      not state.creator_down and Process.alive?(state.creator) and
        Process.alive?(endpoint) and now() < deadline

    cond do
      live and match?(%{pid: ^endpoint, down: false}, state.endpoint) ->
        {:reply, {:ok, state.endpoint.token}, state}

      live and state.endpoint == nil and map_size(state.sessions) == 0 ->
        token = make_ref()
        entry = %{pid: endpoint, monitor: Process.monitor(endpoint), token: token, down: false}
        {:reply, {:ok, token}, %{state | endpoint: entry}}

      true ->
        {:reply, {:error, :original_connection_generation_unresolved}, state}
    end
  end

  def handle_call({:open, token, endpoint, options, deadline}, _from, state) do
    valid =
      match?(%{pid: ^endpoint, token: ^token, down: false}, state.endpoint) and
        not state.creator_down and Process.alive?(state.creator) and Process.alive?(endpoint) and
        now() < deadline and map_size(state.sessions) < 2

    if valid do
      generation = %{owner: self(), token: token, endpoint: endpoint, creator: state.creator}
      # Session.init performs no carrier effect. Register its concrete PID and
      # monitor before the only activation message can enter Carrier.open.
      case GenServer.start(
             Snakepit.Binding.Guest.Session,
             {options, endpoint, deadline, generation}
           ) do
        {:ok, session} ->
          entry = %{
            monitor: Process.monitor(session),
            down: false,
            retired: nil,
            reclaimed: false
          }

          next = put_in(state.sessions[session], entry)
          send(session, {:acquire, token})
          {:reply, {:ok, session}, next}

        error ->
          {:reply, error, state}
      end
    else
      {:reply, {:error, :original_connection_generation_unresolved}, state}
    end
  end

  def handle_call({:reconciled, token, connection}, {endpoint, _}, state) do
    if match?(%{pid: ^endpoint, token: ^token, down: false}, state.endpoint) do
      state =
        if Map.has_key?(state.sessions, connection),
          do: put_in(state.sessions[connection].reclaimed, true),
          else: state

      next = release(state, connection)

      if next.creator_down and map_size(next.sessions) == 0,
        do: {:stop, :normal, :ok, next},
        else: {:reply, :ok, next}
    else
      {:reply, {:error, :original_connection_differs}, state}
    end
  end

  def handle_call(:snapshot, _, state) do
    {:reply,
     %{
       capacity: 2,
       charged: map_size(state.sessions),
       physical_unresolved:
         Enum.count(state.sessions, fn {_, entry} ->
           entry.down == false or not match?({:ok, _}, entry.retired)
         end),
       original_endpoint: state.endpoint && state.endpoint.pid,
       original_down: state.endpoint != nil and state.endpoint.down,
       unresolved: Enum.count(state.sessions, fn {_, entry} -> entry.down != false end)
     }, state}
  end

  def handle_call(_, _, state), do: {:reply, {:error, :invalid_connection_request}, state}

  @impl true
  def handle_info({:retired, token, session, physical, safe}, state) do
    if current?(state, token, session) and is_boolean(safe) do
      next = put_in(state.sessions[session].retired, {physical, safe})
      continue(release(next, session))
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, pid, reason}, state) do
    cond do
      monitor == state.creator_monitor ->
        # No successor is allocated if the stable host disappears. Original
        # Sessions still own their effects and actual retirement below.
        if state.endpoint do
          Enum.each(state.sessions, fn {session, _} ->
            send(session, {:generation_lost, state.endpoint.token})
          end)
        end

        # Physical socket retirement alone does not discharge an application
        # whose Hello might have entered its factory. Retain that exact charge
        # for the already-authorized original-evidence reconciliation path.
        continue(%{state | creator_down: true})

      state.endpoint != nil and monitor == state.endpoint.monitor and pid == state.endpoint.pid ->
        Enum.each(state.sessions, fn {session, _} ->
          send(session, {:generation_lost, state.endpoint.token})
        end)

        continue(clear_generation(%{state | endpoint: %{state.endpoint | down: true}}))

      match?(%{monitor: ^monitor}, state.sessions[pid]) ->
        continue(release(put_in(state.sessions[pid].down, {pid, reason}), pid))

      true ->
        {:noreply, state}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  defp current?(state, token, session),
    do:
      state.endpoint != nil and state.endpoint.token == token and
        Map.has_key?(state.sessions, session)

  defp release(state, session) do
    case state.sessions[session] do
      %{down: {^session, _}, retired: {:ok, safe}, reclaimed: reclaimed} when safe or reclaimed ->
        clear_generation(%{state | sessions: Map.delete(state.sessions, session)})

      _ ->
        state
    end
  end

  defp clear_generation(%{endpoint: %{down: true}, sessions: sessions} = state)
       when map_size(sessions) == 0,
       do: %{state | endpoint: nil}

  defp clear_generation(state), do: state

  defp continue(%{creator_down: true, sessions: sessions} = state) when map_size(sessions) == 0,
    do: {:stop, :normal, state}

  defp continue(state), do: {:noreply, state}

  @impl true
  def format_status(status),
    do:
      status
      |> Map.put(:state, :redacted_connection_admission)
      |> Map.put(:message, :redacted_connection_message)
      |> Map.put(:reason, :redacted_connection_failure)
end
