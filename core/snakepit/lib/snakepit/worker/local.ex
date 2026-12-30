defmodule Snakepit.Worker.Local do
  @moduledoc false
  alias Snakepit.Carrier.LocalPort

  def open(path, pid), do: LocalPort.open(path, pid)

  def send_frame(port, frame) do
    {result, _} = LocalPort.send_frame(port, frame)
    result
  end

  def close(port), do: LocalPort.close(port)
end
