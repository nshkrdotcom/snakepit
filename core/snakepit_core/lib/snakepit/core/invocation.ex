defmodule Snakepit.Core.Invocation do
  @moduledoc "Unbound generated call. Only interface data crosses selection and placement."
  alias Snakepit.Core.{Error, OperationRef, Value}
  @enforce_keys [:ref, :input]
  defstruct @enforce_keys
  @type t :: %__MODULE__{ref: OperationRef.t(), input: %{optional(binary()) => Value.t()}}

  def validate(%__MODULE__{ref: ref, input: input} = call) when map_size(call) == 3 do
    if OperationRef.valid?(ref),
      do: Value.validate_slots(input),
      else: {:error, Error.new(:invalid_contract)}
  end

  def validate(_), do: {:error, Error.new(:invalid_invocation)}
end
