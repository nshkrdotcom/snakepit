defmodule Snakepit.Core.Error do
  @moduledoc "Bounded, language-neutral failure detail. Codes received from a peer stay binaries."
  @enforce_keys [:code]
  defstruct [:code, message: "", details: %{}]
  @type t :: %__MODULE__{code: atom() | binary(), message: binary(), details: map()}
  def new(code, message \\ "", details \\ %{}),
    do: %__MODULE__{code: code, message: message, details: details}

  def deferred(feature) when is_binary(feature),
    do: {:error, new(:not_implemented, "Deferred capability", %{"feature" => feature})}
end
