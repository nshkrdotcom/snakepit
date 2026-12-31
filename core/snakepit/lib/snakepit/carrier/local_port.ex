defmodule Snakepit.Carrier.LocalPort do
  @moduledoc "Private native relay: reserve listener, bind exact child PID, then carry one bounded delivery."
  @behaviour Snakepit.Carrier
  @maximum 8_388_612
  defp now, do: System.monotonic_time(:millisecond)
  @impl true
  def open(path, context) when is_binary(path) and is_map(context) do
    bootstrap = :crypto.strong_rand_bytes(80)
    case acquire_port(path) do
      {:ok, port} -> prepare(port, bootstrap, context)
      {:error, _} = error -> error
    end
  end
  def open(_, _), do: {:error, :local_channel_unavailable}

  defp acquire_port(path) do
    {:ok, Port.open({:spawn_executable, String.to_charlist(path)}, [
      :binary, :exit_status, :use_stdio, {:packet, 4},
      {:busy_limits_port, {@maximum + 8, @maximum + 9}},
      {:busy_limits_msgq, {@maximum + 8, @maximum + 9}}])}
  rescue _ in [ArgumentError, ErlangError] -> {:error, :local_channel_unavailable} end

  defp prepare(port, bootstrap, context) do
    # Acquisition has already happened. Every error from this point keeps the
    # original helper owned until its actual exit-status event is consumed.
    result = try do
      remaining = max(0, context.deadline - now())
      if remaining > 0 and Port.command(port, <<"PREP", remaining::32, bootstrap::binary>>, [:nosuspend]) do
        receive do
          {^port, {:data, "bound"}} -> :prepared
          {^port, {:exit_status, _}} -> :retired
        after remaining -> :expired end
      else
        :failed
      end
    rescue _ -> :failed
    catch _, _ -> :failed end

    case result do
      :prepared ->
        {:ok, %{port: port, bootstrap: bootstrap, bound: false, pending: false,
          native_exit: nil, deadline: context.deadline},
         {:inherited_bootstrap, %{local_bootstrap: bootstrap}}}
      :retired ->
        # The original terminal event was already consumed; never wait twice.
        {:error, :local_reservation_failed}
      failure ->
        close(%{port: port})
        {:error, if(failure == :expired, do: :local_reservation_expired, else: :local_reservation_failed)}
    end
  end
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
  def handle_info(%{port: port} = state, {port, {:exit_status, status}}), do: {:lost, %{state | native_exit: status}}
  def handle_info(_, _), do: :unmatched
  @impl true
  def close(%{native_exit: status}) when is_integer(status), do: :ok
  def close(%{port: port}) do
    # STOP is consumed by the helper's independent controller reader. The
    # helper process actually exits before this owner releases its charge.
    # A busy write or unavailable OS completion leaves this same owner live.
    try do Port.command(port, "STOP", [:nosuspend])
    rescue _ in [ArgumentError, ErlangError] -> :unresolved end
    receive do
      {^port, {:exit_status, _}} -> :ok
    end
  end
  @impl true
  def handle(state), do: state.port
  def valid_spec?(path) when is_binary(path), do: Path.type(path) == :absolute and File.regular?(path)
  def valid_spec?(_), do: false
end
