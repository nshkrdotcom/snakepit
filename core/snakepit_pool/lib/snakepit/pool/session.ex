defmodule Snakepit.Pool.Session do
  @moduledoc """
  Concurrent scheduler port. Reserve against aggregate and lane capacity,
  preserve owner and downstream exchange key, forward credit and cancellation,
  and retain the reservation through quiescence or isolation. Never spawn a
  blocking invocation task per stream or infer cessation from a timeout.
  """
  @behaviour Snakepit.Core.Session.Service
  alias Snakepit.Core.Error
  defstruct [:model, :catalog_index, reservations: %{}, pending_bytes: 0]
  @impl true
  def submit(_pool, _request, _owner, _reply_to), do: Error.deferred("pool.session.submit")
  @impl true
  def control(_pool, _command, _sender), do: Error.deferred("pool.session.control")
end
