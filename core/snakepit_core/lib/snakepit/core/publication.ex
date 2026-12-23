defmodule Snakepit.Core.Publication do
  @moduledoc """
  Serial profile only. Concurrent sessions use Snakepit.Core.Session ports and delivery tokens.
  The original consumer confirms a resource through this local handoff.
  The endpoint owns the confirmation function and its deadline. A scheduler
  neither acquires the resource nor confirms it for the owner.
  """
  @enforce_keys [:owner, :result, :confirm]
  defstruct [:owner, :result, :confirm]
end
