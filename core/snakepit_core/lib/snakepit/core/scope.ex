defmodule Snakepit.Core.Scope do
  @moduledoc "An owner's reference authority, fenced by authority epoch and resource lifetime domain."
  alias Snakepit.Core.{Contract, Value}
  @enforce_keys [:authority_id, :authority_epoch, :domain_id, :domain_epoch, :id, :owner_id]
  defstruct [
    :authority_id,
    :authority_epoch,
    :domain_id,
    :domain_epoch,
    :id,
    :owner_id,
    generation: 0,
    pool: nil
  ]

  @type t :: %__MODULE__{
          authority_id: binary(),
          authority_epoch: binary(),
          domain_id: binary(),
          domain_epoch: binary(),
          id: binary(),
          owner_id: binary(),
          generation: non_neg_integer(),
          pool: map() | nil
        }
  @identities [:authority_id, :authority_epoch, :domain_id, :domain_epoch, :id, :owner_id]
  @fields @identities ++ [:generation, :pool]

  def validate(%__MODULE__{} = scope) do
    if Contract.fields(scope, @identities) and is_integer(scope.generation) and
         scope.generation in 0..4_294_967_295 and
         (is_nil(scope.pool) or is_map(scope.pool)) do
      Value.validate(scope.pool, max_depth: 4, max_items: 64, max_bytes: 4096)
    else
      Contract.error(
        :invalid_scope,
        "Scope requires complete authority and resource-domain fences"
      )
    end
  end

  def validate(_), do: Contract.error(:invalid_scope, "Expected a Scope")

  def valid_for?(%__MODULE__{} = scope, identity) when is_map(identity) do
    Enum.all?(
      [:authority_id, :authority_epoch, :domain_id, :domain_epoch],
      &(Map.get(scope, &1) == Map.get(identity, &1))
    )
  end

  def valid_for?(_, _), do: false

  def to_map(%__MODULE__{} = scope),
    do: Map.new(@fields, &{Atom.to_string(&1), Map.get(scope, &1)})

  def from_map(map) when is_map(map) do
    if MapSet.new(Map.keys(map)) != MapSet.new(Enum.map(@fields, &Atom.to_string/1)) do
      Contract.error(:invalid_scope, "Unexpected identity fields")
    else
      scope = struct(__MODULE__, Map.new(@fields, &{&1, Map.get(map, Atom.to_string(&1))}))

      case validate(scope) do
        :ok -> {:ok, scope}
        error -> error
      end
    end
  end

  def from_map(_), do: Contract.error(:invalid_scope, "Expected a scope map")
end
