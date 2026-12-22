defmodule Snakepit.Worker.Observation do
  @moduledoc "Best-effort synchronous diagnostic callbacks. Observations grant no authority."
  def emit(nil, _, _, _), do: :ok

  def emit(sink, event, measurements, metadata) when is_function(sink, 3) do
    try do
      sink.(event, measurements, metadata)
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    :ok
  end
end
