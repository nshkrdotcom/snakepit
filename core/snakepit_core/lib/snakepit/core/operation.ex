defmodule Snakepit.Core.Operation.Slots do
  @moduledoc "Named argument roots of a reviewed dispatch. Names are control, never user map keys."
  @enforce_keys [:values]
  defstruct [:values]
  @type t :: %__MODULE__{values: %{optional(binary()) => Snakepit.Core.Value.t()}}
end

defmodule Snakepit.Core.Operation do
  @moduledoc "Concrete dispatch or explicitly direct operation. ref is the authoritative semantic pair; namespace/name/payload are its actual dispatch projection. Dynamic operations have nil ref. The backend must verify correspondence before effects."
  alias Snakepit.Core.{Contract, OperationRef, Value}
  @enforce_keys [:namespace, :name, :payload]
  defstruct [:namespace, :name, :payload, :ref]

  @type t :: %__MODULE__{
          namespace: binary(),
          name: binary(),
          payload: Value.t() | __MODULE__.Slots.t(),
          ref: OperationRef.t() | nil
        }

  def validate(%__MODULE__{namespace: namespace, name: name, payload: payload, ref: ref}) do
    if Contract.id?(namespace) and Contract.id?(name) and
         (is_nil(ref) or OperationRef.valid?(ref)),
       do: validate_payload(payload, ref),
       else:
         Contract.error(:invalid_operation, "Operation names must be nonempty bounded strings")
  end

  def validate(_), do: Contract.error(:invalid_operation, "Expected an Operation")

  defp validate_payload(%__MODULE__.Slots{values: slots}, ref) when not is_nil(ref),
    do: Value.validate_slots(slots)

  defp validate_payload(value, _), do: Value.validate(value)
end
