defmodule Snakepit.Core.Publication do
  @moduledoc """
  Serial profile only. Concurrent sessions use Snakepit.Core.Session ports and delivery tokens.
  Effect-local resource handoff between a service, forwarding executor and the
  original consumer. Not a portable value, acknowledgment of scalar results,
  or a durable acceptance record. The endpoint owns the confirmation function
  and its deadline; the pool only forwards the envelope.
  """
  @enforce_keys [:owner, :result, :confirm]
  defstruct [:owner, :result, :confirm]
end
