defmodule Snakepit.Core.Requirements do
  @moduledoc "Host-local bounded, declarative suitability constraints; not remote authorization."
  alias Snakepit.Core.{Error, Value}

  defstruct capabilities: %{},
            labels: %{},
            profile: nil,
            environment_claims: %{},
            approved_fences: nil

  @type t :: %__MODULE__{
          capabilities: map(),
          labels: map(),
          profile: binary() | nil,
          environment_claims: map(),
          approved_fences: [map()] | nil
        }

  def validate(nil), do: :ok

  def validate(%__MODULE__{} = req) do
    if Enum.all?([req.capabilities, req.labels, req.environment_claims], &is_map/1) and
         (is_nil(req.profile) or is_binary(req.profile)) and valid_fences?(req.approved_fences) do
      Value.validate(
        %{
          "capabilities" => req.capabilities,
          "labels" => req.labels,
          "profile" => req.profile,
          "claims" => req.environment_claims,
          "approved_fences" => req.approved_fences
        },
        max_depth: 12,
        max_items: 256,
        max_bytes: 16_384
      )
    else
      {:error, Error.new(:invalid_requirements)}
    end
  end

  def validate(_), do: {:error, Error.new(:invalid_requirements)}

  def satisfied?(nil, _), do: :ok

  def satisfied?(%__MODULE__{} = req, facts) do
    with :ok <- validate(req) do
      if subset?(req.capabilities, facts.capabilities) and subset?(req.labels, facts.labels) and
           subset?(req.environment_claims, facts.environment_claims) and
           (is_nil(req.approved_fences) or fence(facts) in req.approved_fences) and
           (is_nil(req.profile) or req.profile == facts.profile),
         do: :ok,
         else: {:error, Error.new(:requirements_unsatisfied)}
    end
  end

  @fence_keys [:authority_id, :authority_epoch, :worker_id, :incarnation_id, :session_id]
  def fence(facts), do: Map.new(@fence_keys, &{Atom.to_string(&1), Map.get(facts, &1)})
  def valid_fences?(nil), do: true

  def valid_fences?(fences) when is_list(fences) do
    length(fences) <= 32 and
      Enum.all?(fences, fn f ->
        is_map(f) and
          Enum.sort(Map.keys(f)) == Enum.sort(Enum.map(@fence_keys, &Atom.to_string/1)) and
          Enum.all?(f, fn {k, v} ->
            (k == "session_id" and is_nil(v)) or Snakepit.Core.Contract.id?(v)
          end)
      end)
  end

  def valid_fences?(_), do: false

  def with_approved_fences(req, fences) do
    req = req || %__MODULE__{}

    with :ok <- validate(req), true <- valid_fences?(fences) do
      selected =
        case {req.approved_fences, fences} do
          {nil, right} -> right
          {left, nil} -> left
          {left, right} -> Enum.filter(left, &(&1 in right))
        end

      result = %{req | approved_fences: selected}
      with :ok <- validate(result), do: {:ok, result}
    else
      _ -> {:error, Error.new(:invalid_requirements)}
    end
  end

  # Nested maps express conjunction; other values require exact equality.
  defp subset?(wanted, actual) when is_map(wanted) and is_map(actual),
    do:
      Enum.all?(wanted, fn {k, v} ->
        Map.has_key?(actual, k) and subset?(v, Map.fetch!(actual, k))
      end)

  defp subset?(wanted, actual), do: wanted === actual
end
