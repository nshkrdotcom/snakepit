defmodule Snakepit.Worker.Recovery do
  @moduledoc """
  Full-only decision boundary. Reclaim is the existing lifecycle policy.
  Adoption is a distinct future protocol, never inferred from a reconnect.
  The provider supplies exclusive authority and verified identity evidence.
  """
  alias Snakepit.Core.Error

  def next(:reclaim, :present), do: {:ok, :reclaim_original}
  def next(:reclaim, :absent_confirmed), do: {:ok, :retire_record}
  def next(:reclaim, :uncertain), do: {:ok, :inspect_original}
  def next(:adopt, :present), do: {:ok, :acquire_exclusive_authority}
  def next(:adopt, :exclusive), do: {:ok, :verify_original_release_and_containment}
  def next(:adopt, :identity_verified), do: {:ok, :fence_previous_controller}
  def next(:adopt, :fenced), do: {:ok, :rotate_and_authenticate}
  def next(:adopt, :fresh_peer), do: Error.deferred("independent.issue_new_epoch")
  def next(_, _), do: {:error, Error.new(:recovery_quarantined)}
end
