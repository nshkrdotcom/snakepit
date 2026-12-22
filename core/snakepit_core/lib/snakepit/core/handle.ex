defmodule Snakepit.Core.Handle do
  @moduledoc "Inert portable resource reference. Possession alone never transfers scope ownership."
  alias Snakepit.Core.{Contract, Scope}

  @enforce_keys [
    :authority_id,
    :authority_epoch,
    :domain_id,
    :domain_epoch,
    :scope_id,
    :scope_generation,
    :owner_id,
    :id,
    :kind
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          authority_id: binary(),
          authority_epoch: binary(),
          domain_id: binary(),
          domain_epoch: binary(),
          scope_id: binary(),
          scope_generation: non_neg_integer(),
          owner_id: binary(),
          id: binary(),
          kind: binary()
        }
  @fields @enforce_keys

  def validate(%__MODULE__{} = handle) do
    if Contract.fields(handle, @fields -- [:scope_generation]) and
         is_integer(handle.scope_generation) and
         handle.scope_generation in 0..4_294_967_295,
       do: :ok,
       else:
         Contract.error(
           :invalid_handle,
           "Handle requires complete scope and resource-domain fences"
         )
  end

  def validate(_), do: Contract.error(:invalid_handle, "Expected a Handle")

  def valid_for?(%__MODULE__{} = handle, %Scope{} = scope) do
    handle.scope_id == scope.id and handle.scope_generation == scope.generation and
      Enum.all?(
        [:authority_id, :authority_epoch, :domain_id, :domain_epoch, :owner_id],
        &(Map.get(handle, &1) == Map.get(scope, &1))
      )
  end

  def valid_for?(_, _), do: false

  def to_map(%__MODULE__{} = handle),
    do: Map.new(@fields, &{Atom.to_string(&1), Map.get(handle, &1)})

  def from_map(map) when is_map(map) do
    if MapSet.new(Map.keys(map)) != MapSet.new(Enum.map(@fields, &Atom.to_string/1)) do
      Contract.error(:invalid_handle, "Unexpected identity fields")
    else
      handle = struct(__MODULE__, Map.new(@fields, &{&1, Map.get(map, Atom.to_string(&1))}))

      case validate(handle) do
        :ok -> {:ok, handle}
        error -> error
      end
    end
  end

  def from_map(_), do: Contract.error(:invalid_handle, "Expected a handle map")
end
