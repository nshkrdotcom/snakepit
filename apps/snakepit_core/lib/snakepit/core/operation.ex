defmodule Snakepit.Core.Operation do
  @moduledoc "Language-neutral operation name and portable payload; extension semantics belong to the guest profile."
  alias Snakepit.Core.{Contract, Value}
  @enforce_keys [:namespace, :name, :payload]
  defstruct [:namespace, :name, :payload]
  @type t :: %__MODULE__{namespace: binary(), name: binary(), payload: Value.t()}

  def validate(%__MODULE__{namespace: namespace, name: name, payload: payload}) do
    if Contract.id?(namespace) and Contract.id?(name),
      do: Value.validate(payload),
      else: Contract.error(:invalid_operation, "Operation names must be nonempty bounded strings")
  end

  def validate(_), do: Contract.error(:invalid_operation, "Expected an Operation")
end
