defmodule Snakepit.Core.Requirements do
  @moduledoc "Host-local bounded, declarative suitability constraints; not remote authorization."
  alias Snakepit.Core.{Contract, Error, Value}

  defstruct isolation: nil,
            capabilities: %{},
            labels: %{},
            profile: nil,
            environment_claims: %{},
            approved_fences: nil

  @type t :: %__MODULE__{
          isolation: nil | :external,
          capabilities: map(),
          labels: map(),
          profile: binary() | nil,
          environment_claims: map(),
          approved_fences: [map()] | nil
        }

  def validate(nil), do: :ok

  def validate(%__MODULE__{} = req) do
    if req.isolation in [nil, :external] and
         Enum.all?([req.capabilities, req.labels, req.environment_claims], &is_map/1) and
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

  @doc "Conjoin hard constraints. Never overwrite a conflicting requirement. Nil is unconstrained."
  def combine(left, right) do
    with :ok <- validate(left),
         :ok <- validate(right),
         l = left || %__MODULE__{},
         r = right || %__MODULE__{},
         {:ok, isolation} <- merge_optional(l.isolation, r.isolation),
         {:ok, profile} <- merge_optional(l.profile, r.profile),
         {:ok, caps} <- merge_exact(l.capabilities, r.capabilities),
         {:ok, labels} <- merge_exact(l.labels, r.labels),
         {:ok, claims} <- merge_exact(l.environment_claims, r.environment_claims),
         {:ok, result} <-
           with_approved_fences(
             %__MODULE__{
               isolation: isolation,
               profile: profile,
               capabilities: caps,
               labels: labels,
               environment_claims: claims,
               approved_fences: l.approved_fences
             },
             r.approved_fences
           ),
         true <- result.approved_fences != [],
         :ok <- validate(result) do
      {:ok, result}
    else
      _ -> {:error, Error.new(:requirements_conflict)}
    end
  end

  defp merge_optional(nil, r), do: {:ok, r}
  defp merge_optional(l, nil), do: {:ok, l}
  defp merge_optional(l, r), do: merge_exact(l, r)

  defp merge_exact(l, r) when is_map(l) and is_map(r) do
    Enum.reduce_while(r, {:ok, l}, fn {k, v}, {:ok, acc} ->
      case Map.fetch(acc, k) do
        :error ->
          {:cont, {:ok, Map.put(acc, k, v)}}

        {:ok, old} ->
          merge_field(acc, k, old, v)
      end
    end)
  end

  defp merge_exact(v, v), do: {:ok, v}
  defp merge_exact(_, _), do: {:error, Error.new(:requirements_conflict)}

  defp merge_field(acc, k, old, v) do
    case merge_exact(old, v) do
      {:ok, combined} -> {:cont, {:ok, Map.put(acc, k, combined)}}
      error -> {:halt, error}
    end
  end

  @doc "Advisory suitability only. Final admission additionally checks the contract and host policy."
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
  def fence(%{authority: authority}) when is_map(authority), do: authority

  def fence(facts) do
    keys =
      if is_binary(Map.get(facts, :worker_id)),
        do: @fence_keys,
        else: [:authority_id, :authority_epoch]

    Map.new(keys, &{Atom.to_string(&1), Map.get(facts, &1)})
  end

  def valid_fences?(nil), do: true

  def valid_fences?(fences) when is_list(fences) do
    length(fences) <= 32 and
      Enum.all?(fences, fn f ->
        full_fence?(f) or
          (is_map(f) and
             Enum.sort(Map.keys(f)) in [
               ~w(authority_epoch authority_id),
               Enum.sort(Enum.map(@fence_keys, &Atom.to_string/1))
             ] and
             Enum.all?(f, fn {k, v} ->
               (k == "session_id" and is_nil(v)) or Contract.id?(v)
             end))
      end)
  end

  def valid_fences?(_), do: false

  defp full_fence?(%{"custody_ref" => custody} = fence) when map_size(fence) == 7 do
    Enum.sort(Map.keys(fence)) ==
      ~w(authority_epoch authority_id custody_ref domain_epoch incarnation_id session_id worker_id) and
      Enum.all?(~w(worker_id authority_id), &Contract.id?(fence[&1])) and
      Enum.all?(~w(authority_epoch domain_epoch incarnation_id session_id), fn key ->
        is_binary(fence[key]) and Regex.match?(~r/\A[0-9a-f]{32}\z/, fence[key]) and
          fence[key] != String.duplicate("0", 32)
      end) and fence["domain_epoch"] == fence["incarnation_id"] and
      (is_nil(custody) or
         (is_map(custody) and map_size(custody) == 2 and
            Contract.id?(custody["provider"]) and is_binary(custody["identity_sha256"]) and
            Regex.match?(~r/\A[0-9a-f]{64}\z/, custody["identity_sha256"])))
  end

  defp full_fence?(_), do: false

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
