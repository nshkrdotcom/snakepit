defmodule Snakepit.Worker.Recovery do
  @moduledoc """
  Full-only decision boundary. Reclaim is the existing lifecycle policy.
  Successor authority is cleanup-only; reconnect never grants application adoption.
  The provider supplies exclusive authority and verified identity evidence.
  """
  alias Snakepit.Core.Error

  def next(:reclaim, :present), do: {:ok, :reclaim_original}
  def next(:reclaim, :absent_confirmed), do: {:ok, :retire_record}
  def next(:reclaim, :uncertain), do: {:ok, :inspect_original}
  def next(_, _), do: {:error, Error.new(:recovery_quarantined)}
end
