defmodule Snakepit.Core.Definition do
  @moduledoc """
  Trusted local implementation installed by the host. The adapter validates
  bounded semantic input and constructs the only permitted dispatch from
  approved data. No discovery, user code, transport or I/O in these decisions.
  """
  alias Snakepit.Core.{Error, Operation, Value}
  @enforce_keys [:ref, :binding_id, :adapter, :spec]
  defstruct @enforce_keys ++ [result: :dynamic, consumes: [], mutates: []]
  @type t :: %__MODULE__{}
  @callback lower(t(), Value.t(), boolean()) :: {:ok, Operation.t()} | {:error, Error.t()}
  @callback validate_result(t(), Value.t()) :: :ok | :error
end

defmodule Snakepit.Core.Catalog do
  @moduledoc """
  Immutable per-release dispatch index. The host verifies release provenance
  before installation. Only its content-pinned ID appears in eligibility.
  """
  alias Snakepit.Core.{Contract, Definition, Error, Invocation, Operation, OperationRef, Request}
  @enforce_keys [:id, :deployment_id, :entries]
  defstruct @enforce_keys

  defmodule Prepared do
    @moduledoc "Local single-attempt projection. Never accepted from the caller."
    @enforce_keys [:operation]
    defstruct @enforce_keys ++ [:definition, :catalog_id, :deployment_id]
  end

  def new(id, deployment, definitions)
      when is_list(definitions) and length(definitions) in 1..4096 do
    with true <- Contract.id?(id) and Contract.id?(deployment),
         true <- Enum.all?(definitions, &valid?/1),
         true <- length(Enum.uniq_by(definitions, & &1.ref)) == length(definitions),
         true <- length(Enum.uniq_by(definitions, & &1.binding_id)) == length(definitions) do
      {:ok,
       %__MODULE__{
         id: id,
         deployment_id: deployment,
         entries: Map.new(definitions, &{&1.ref, &1})
       }}
    else
      _ -> {:error, Error.new(:invalid_catalog)}
    end
  end

  def new(_, _, _), do: {:error, Error.new(:invalid_catalog)}

  defp valid?(%Definition{
         ref: ref,
         binding_id: id,
         adapter: adapter,
         result: result,
         consumes: consumes,
         mutates: mutates
       })
       when result in [:copy, :handle, :dynamic] and is_list(consumes) and is_list(mutates) and
              length(consumes) + length(mutates) <= 64 do
    consumes = consumes ++ mutates

    OperationRef.valid?(ref) and Contract.id?(id) and is_atom(adapter) and
      adapter not in [nil, true, false] and
      Enum.uniq(consumes) == consumes and
      Enum.all?(consumes, fn name ->
        is_binary(name) and byte_size(name) in 1..64 and
          Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, name)
      end)
  end

  defp valid?(_), do: false

  def bindings(%__MODULE__{entries: entries}),
    do: Map.new(entries, fn {ref, d} -> {ref, d.binding_id} end)

  def prepare(
        %__MODULE__{} = catalog,
        %Request{operation: %Invocation{ref: ref, input: input}} = request
      ) do
    with :ok <- Request.validate(request),
         {:ok, %Definition{ref: ^ref} = d} <- Map.fetch(catalog.entries, ref),
         {:ok, %Operation{ref: ^ref} = op} <- d.adapter.lower(d, input, request.scope != nil),
         true <- op.namespace != "snakepit.resource",
         :ok <- Operation.validate(op) do
      {:ok,
       %Prepared{
         operation: op,
         definition: d,
         catalog_id: catalog.id,
         deployment_id: catalog.deployment_id
       }}
    else
      {:error, %Error{}} = error -> error
      _ -> {:error, Error.new(:unapproved_dispatch)}
    end
  rescue
    _ -> {:error, Error.new(:invalid_definition)}
  catch
    _, _ -> {:error, Error.new(:invalid_definition)}
  end

  def prepare(_, %Request{operation: %Operation{ref: nil} = direct} = request) do
    with :ok <- Request.validate(request), do: {:ok, %Prepared{operation: direct}}
  end

  def prepare(_, _), do: {:error, Error.new(:unapproved_dispatch)}
end
