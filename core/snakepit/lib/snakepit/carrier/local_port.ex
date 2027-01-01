defmodule Snakepit.Carrier.LocalPort do
  @moduledoc "Private native relay: reserve listener, bind exact child PID, then carry one bounded delivery."
  @behaviour Snakepit.Carrier
  @maximum 8_388_612
  defp now, do: System.monotonic_time(:millisecond)
  @impl true
  def open(path, context) when is_binary(path) and is_map(context) do
    bootstrap = :crypto.strong_rand_bytes(80)

    port =
      Port.open({:spawn_executable, String.to_charlist(path)}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:packet, 4},
        # One complete SEND (including packet:4) plus the eight-byte STOP packet.
        # Data has one outstanding slot; retirement cannot lose its control room.
        {:busy_limits_port, {@maximum + 24, @maximum + 25}},
        {:busy_limits_msgq, {@maximum + 24, @maximum + 25}}
      ])

    # Once acquired, this exact Port stays on the preparation stack through
    # every failure until its original exit status and disposal are observed.
    reserve(port, bootstrap, context.deadline)
  end

  def open(_, _), do: {:error, :local_channel_unavailable}

  defp reserve(port, bootstrap, deadline) do
    remaining = max(0, deadline - now())

    result =
      try do
        if remaining > 0 and
             Port.command(port, <<"PREP", remaining::32, bootstrap::binary>>, [:nosuspend]) do
          receive do
            {^port, {:data, "bound"}} -> :bound
            {^port, {:exit_status, _}} -> :exited
          after
            remaining -> :expired
          end
        else
          :failed
        end
      rescue
        _ -> :failed
      catch
        _, _ -> :failed
      end

    case result do
      :bound ->
        {:ok,
         %{
           port: port,
           bootstrap: bootstrap,
           bound: false,
           pending: false,
           exit_status: nil,
           deadline: deadline,
           body_limit: 32_768
         }, {:inherited_bootstrap, %{local_bootstrap: bootstrap}}}

      :exited ->
        wait_original_port(port)
        {:error, :local_reservation_failed}

      reason ->
        :ok = stop_and_wait(port)

        {:error,
         if(reason == :expired, do: :local_reservation_expired, else: :local_reservation_failed)}
    end
  end

  @impl true
  def handoff(%{exit_status: code}, _) when is_integer(code), do: :ok

  def handoff(%{port: port}, recipient) do
    true = Port.connect(port, recipient)
    Process.unlink(port)
    :ok
  rescue
    _ -> {:error, :carrier_handoff_failed}
  end

  @impl true
  def retirement(%{port: port}), do: port
  @impl true
  def bind(%{bound: false, port: port} = state, %{os_pid: pid, custody_ref: ref})
      when is_integer(pid) and pid in 1..2_147_483_647 and not is_nil(ref) do
    if now() < state.deadline and Port.command(port, <<"BIND", pid::32>>, [:nosuspend]),
      do: {:ok, %{state | bound: true}, %{custody_ref: ref, os_pid: pid, peer: :local_kernel}},
      else: {:error, :local_bind_failed}
  rescue
    _ -> {:error, :local_bind_failed}
  end

  def bind(_, _), do: {:error, :invalid_acquired_peer}
  @impl true
  def send_frame(%{port: port, pending: false, bound: true} = state, frame)
      when is_binary(frame) and byte_size(frame) <= @maximum do
    remaining = max(0, state.deadline - now())
    limit = Map.get(state, :body_limit, 32_768)

    cond do
      not is_integer(limit) or limit not in 5..8_388_608 or byte_size(frame) > limit + 4 ->
        {:lost, state}

      remaining == 0 ->
        {:lost, state}

      Port.command(port, <<"SEND", remaining::32, limit::32, frame::binary>>, [:nosuspend]) ->
        {:accepted, %{state | pending: true}}

      true ->
        {:busy, state}
    end
  rescue
    _ in [ArgumentError, ErlangError] -> {:lost, state}
  end

  def send_frame(%{pending: true} = state, _), do: {:busy, state}
  def send_frame(state, _), do: {:lost, state}
  @impl true
  def handle_info(%{port: port} = state, {port, {:data, bytes}}) when is_binary(bytes),
    do: {:frame, bytes, %{state | pending: false}}

  def handle_info(%{port: port} = state, {port, {:exit_status, code}}),
    do: {:lost, %{state | exit_status: code}}

  def handle_info(_, _), do: :unmatched
  @impl true
  def close(%{exit_status: code}) when is_integer(code), do: :ok
  def close(%{port: port}), do: stop_and_wait(port)

  defp stop_and_wait(port) do
    # Only an actual child exit status is sufficient. Port.close/port DOWN alone
    # can precede OS child cessation and must not release the helper obligation.
    try do
      Port.command(port, "STOP", [:nosuspend])
    rescue
      _ -> :unobserved
    catch
      _, _ -> :unobserved
    end

    receive do
      {^port, {:exit_status, _}} -> :ok
    end

    wait_original_port(port)
  end

  defp wait_original_port(port) do
    monitor = :erlang.monitor(:port, port)

    receive do
      {:DOWN, ^monitor, :port, ^port, _} -> :ok
    end
  end

  @impl true
  def handle(state), do: state.port

  def valid_spec?(path) when is_binary(path),
    do: Path.type(path) == :absolute and File.regular?(path)

  def valid_spec?(_), do: false
end
