defmodule Snakepit.Worker.Local do
  @moduledoc false

  def open(path, pid) when is_integer(pid) and pid > 0 do
    port =
      Port.open({:spawn_executable, String.to_charlist(path)}, [
        :binary,
        :exit_status,
        :use_stdio,
        {:packet, 4}
      ])

    bootstrap = :crypto.strong_rand_bytes(80)
    send_frame(port, <<pid::32, bootstrap::binary>>)
    {port, {:binding, <<"PITL", bootstrap::binary>>}}
  end

  def send_frame(port, frame) do
    if not Port.command(port, frame, [:nosuspend]), do: throw(:lost)
    :ok
  end
end
