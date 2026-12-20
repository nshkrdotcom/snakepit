defmodule Snakepit.Core.Target do
  @moduledoc "Portable selection descriptor. `node` places an authority, never a guest network endpoint."
  alias Snakepit.Core.Contract
  @enforce_keys [:authority_id, :selector]
  defstruct [:authority_id, :selector, node: :local]
  @type selector :: {:backend | :worker | :pool | binary(), binary()}
  @type t :: %__MODULE__{authority_id: binary(), selector: selector(), node: :local | binary()}

  def validate(%__MODULE__{authority_id: authority, selector: {kind, id}, node: node}) do
    if Contract.id?(authority) and Contract.id?(id) and
         (kind in [:backend, :worker, :pool] or Contract.id?(kind)) and
         (node == :local or Contract.id?(node)),
       do: :ok,
       else:
         Contract.error(
           :invalid_target,
           "Target requires portable authority, selector and node labels"
         )
  end

  def validate(_), do: Contract.error(:invalid_target, "Expected a Target")
end
