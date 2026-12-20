defmodule Snakepit.GRPC.SessionBinding do
  @moduledoc """
  Concurrent Exchange port for snakepit_session.proto. Requires separately
  generated stubs and authenticated negotiation. Never falls back to Invoke.
  """
  @behaviour Snakepit.Core.Session.Binding
  alias Snakepit.Core.Error
  @impl true
  def connect(_driver, _offer, _sink), do: Error.deferred("grpc.session.connect")
  @impl true
  def enqueue(_driver, _frame), do: Error.deferred("grpc.session.enqueue")
  @impl true
  def disconnect(_driver, _epoch), do: Error.deferred("grpc.session.disconnect")
end
