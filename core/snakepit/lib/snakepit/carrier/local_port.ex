defmodule Snakepit.Carrier.LocalPort do
  @moduledoc """
  `Snakepit.Carrier` backed by the disposable `snakepit-local` Erlang Port relay.

  Used on Windows (private DACL named pipe) and whenever a caller explicitly
  passes `channel: {:local, relay_path}`.
  """
  @behaviour Snakepit.Carrier

  @maximum 8_388_612

  @impl Snakepit.Carrier
  def open(path, pid) when is_binary(path) and is_integer(pid) and pid > 0 do
    port =
      Port.open({:spawn_executable, String.to_charlist(path)}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:packet, 4},
        {:busy_limits_port, {8_388_612, 16_777_224}},
        {:busy_limits_msgq, {8_388_612, 16_777_224}}
      ])

    {:ok, port, generate_bootstrap(), pid}
  rescue
    _ in [ArgumentError, ErlangError] -> {:error, :local_channel_unavailable}
  end

  def open(_, _), do: {:error, :local_channel_unavailable}

  @impl Snakepit.Carrier
  def send_frame(port, frame)
      when is_port(port) and is_binary(frame) and byte_size(frame) <= @maximum do
    result = if Port.command(port, frame, [:nosuspend]), do: :accepted, else: :busy
    {result, port}
  rescue
    _ in [ArgumentError, ErlangError] -> {:lost, port}
  end

  def send_frame(port, _), do: {:lost, port}

  @impl Snakepit.Carrier
  def handle_info(port, {port, {:data, bytes}}) when is_binary(bytes), do: {:frame, bytes, port}
  def handle_info(port, {port, {:exit_status, _}}), do: {:lost, port}
  def handle_info(_port, _message), do: :unmatched

  @impl Snakepit.Carrier
  def close(port) when is_port(port) do
    Port.close(port)
    :ok
  rescue
    _ in [ArgumentError, ErlangError] -> :ok
  end

  def close(_), do: :ok

  @impl Snakepit.Carrier
  def handle(port), do: port

  def valid_spec?(path) when is_binary(path),
    do: Path.type(path) == :absolute and File.regular?(path)

  def valid_spec?(_), do: false

  defp generate_bootstrap do
    bytes = :crypto.strong_rand_bytes(80)
    <<name::binary-size(16), _::binary>> = bytes
    if name == <<0::128>>, do: generate_bootstrap(), else: bytes
  end
end
