defmodule Snakepit.Worker.Local do
  @moduledoc false
  @maximum 8_388_612
  def open(path, pid) when is_integer(pid) and pid > 0 do
    port =
      Port.open({:spawn_executable, String.to_charlist(path)}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:packet, 4},
        {:busy_limits_port, {8_388_612, 16_777_224}},
        {:busy_limits_msgq, {8_388_612, 16_777_224}}
      ])

    {:ok, port, :crypto.strong_rand_bytes(80), pid}
  rescue
    _ in [ArgumentError, ErlangError] -> {:error, :local_channel_unavailable}
  end

  def send_frame(port, frame) when is_binary(frame) and byte_size(frame) <= @maximum do
    if Port.command(port, frame, [:nosuspend]), do: :accepted, else: :busy
  rescue
    _ in [ArgumentError, ErlangError] -> :lost
  end

  def send_frame(_, _), do: :lost

  def close(port) do
    Port.close(port)
    :ok
  rescue
    _ in [ArgumentError, ErlangError] -> :ok
  end
end
