defmodule Snakepit.Carrier.LocalPort do
  @moduledoc "Private native relay: reserve listener, bind exact child PID, then carry one bounded delivery."
  @behaviour Snakepit.Carrier
  @maximum 8_388_612
  defp now, do: System.monotonic_time(:millisecond)
  @impl true
  def open(path, context) when is_binary(path) and is_map(context) do
    bootstrap = :crypto.strong_rand_bytes(80)
    port = Port.open({:spawn_executable, String.to_charlist(path)}, [
      :binary, :exit_status, :use_stdio, {:packet, 4},
      # One complete SEND (including packet:4) plus the eight-byte STOP packet.
      # Data has one outstanding slot; retirement cannot lose its control room.
      {:busy_limits_port, {@maximum + 20, @maximum + 21}},
      {:busy_limits_msgq, {@maximum + 20, @maximum + 21}}])
    remaining = max(0, context.deadline - now())
    if remaining > 0 and Port.command(port, <<"PREP", remaining::32, bootstrap::binary>>, [:nosuspend]) do
      receive do
        {^port, {:data, "bound"}} ->
          {:ok, %{port: port, bootstrap: bootstrap, bound: false, pending: false,
            exit_status: nil, deadline: context.deadline},
           {:inherited_bootstrap, %{local_bootstrap: bootstrap}}}
        {^port, {:exit_status, _}} -> {:error, :local_reservation_failed}
      after remaining -> stop_and_wait(port); {:error, :local_reservation_expired} end
    else
      stop_and_wait(port)
      {:error, :local_reservation_failed}
    end
  rescue _ in [ArgumentError, ErlangError] -> {:error, :local_channel_unavailable} end
  def open(_, _), do: {:error, :local_channel_unavailable}
  @impl true
  def handoff(%{exit_status: code}, _) when is_integer(code), do: :ok
  def handoff(%{port: port}, recipient) do
    true = Port.connect(port, recipient)
    Process.unlink(port)
    :ok
  rescue _ -> {:error, :carrier_handoff_failed} end
  @impl true
  def retirement(%{port: port}), do: port
  @impl true
  def bind(%{bound: false, port: port} = state, %{os_pid: pid, custody_ref: ref})
      when is_integer(pid) and pid in 1..2_147_483_647 and not is_nil(ref) do
    if now() < state.deadline and Port.command(port, <<"BIND", pid::32>>, [:nosuspend]),
      do: {:ok, %{state | bound: true}, %{custody_ref: ref, os_pid: pid, peer: :local_kernel}},
      else: {:error, :local_bind_failed}
  rescue _ -> {:error, :local_bind_failed} end
  def bind(_, _), do: {:error, :invalid_acquired_peer}
  @impl true
  def send_frame(%{port: port, pending: false, bound: true} = state, frame)
      when is_binary(frame) and byte_size(frame) <= @maximum do
    remaining = max(0, state.deadline - now())
    cond do
      remaining == 0 -> {:lost, state}
      Port.command(port, <<"SEND", remaining::32, frame::binary>>, [:nosuspend]) -> {:accepted, %{state | pending: true}}
      true -> {:busy, state}
    end
  rescue _ in [ArgumentError, ErlangError] -> {:lost, state} end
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
    Port.command(port, "STOP", [:nosuspend])
    receive do {^port, {:exit_status, _}} -> :ok end
  rescue _ in [ArgumentError, ErlangError] -> :unresolved end
  @impl true
  def handle(state), do: state.port
  def valid_spec?(path) when is_binary(path), do: Path.type(path) == :absolute and File.regular?(path)
  def valid_spec?(_), do: false
end
