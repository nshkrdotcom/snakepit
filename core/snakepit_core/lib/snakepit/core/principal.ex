defmodule Snakepit.Core.Principal do
  @moduledoc """
  Authority-local attested identity. Delegation references identify a bounded
  local policy record. Reauthorize on use. No credential, PID or trace here.
  """
  alias Snakepit.Core.Contract
  @enforce_keys [:kind, :subject]
  defstruct @enforce_keys ++ [:tenant, :delegation_id]
  @type t :: %__MODULE__{}

  def local, do: %__MODULE__{kind: :local_host, subject: "application"}
  def valid?(%__MODULE__{kind: :local_host} = p), do: p == local()

  def valid?(%__MODULE__{kind: :authenticated} = p) when map_size(p) == 5 do
    Contract.id?(p.subject) and
      Enum.all?([p.tenant, p.delegation_id], &(is_nil(&1) or Contract.id?(&1)))
  end

  def valid?(_), do: false
end
