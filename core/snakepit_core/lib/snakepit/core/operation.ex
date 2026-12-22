defmodule Snakepit.Core.Operation do
  @moduledoc "Concrete dispatch or explicitly direct operation. ref is the authoritative semantic pair; namespace/name/payload are its actual dispatch projection. Dynamic operations have nil ref. The backend must verify correspondence before effects."
  alias Snakepit.Core.{Contract, OperationRef, Value}
  @enforce_keys [:namespace, :name, :payload]
  defstruct [:namespace, :name, :payload, :ref]

  @type t :: %__MODULE__{
          namespace: binary(),
          name: binary(),
          payload: Value.t(),
          ref: OperationRef.t() | nil
        }

  def validate(%__MODULE__{namespace: namespace, name: name, payload: payload, ref: ref}) do
    if Contract.id?(namespace) and Contract.id?(name) and
         (is_nil(ref) or OperationRef.valid?(ref)),
       do: Value.validate(payload),
       else:
         Contract.error(:invalid_operation, "Operation names must be nonempty bounded strings")
  end

  def validate(_), do: Contract.error(:invalid_operation, "Expected an Operation")
end
