defmodule Snakepit.Core.Admission do
  @moduledoc """
  Pure final admission comparison. The backend supplies current trusted deployment
  evidence and a host decision over the actual request (including route, receiver,
  payload, requirements and attempt). Neither a peer claim nor a request ref is a
  grant. The backend must separately verify its approved dispatch table, resource
  ownership, capacity reservation and suitability before effects. No I/O here.
  """
  alias Snakepit.Core.{Contract, Error, OperationRef, Request, Requirements}

  defmodule Evidence do
    @enforce_keys [:authority, :deployment_id, :interfaces, :isolation]
    # Independently established host facts. No peer-supplied claims by default.
    defstruct @enforce_keys ++ [capabilities: %{}, labels: %{}, profile: nil, environment_claims: %{}]
  end

  defmodule Grant do
    @moduledoc "Host-local exact request authorization. Never serialize as guest credentials."
    @enforce_keys [:authority, :deployment_id, :request]
    defstruct @enforce_keys
  end

  def check(%Request{} = request, authority, %Evidence{} = evidence, %Grant{} = grant) do
    req = request.requirements || %Requirements{}
    with :ok <- Request.validate(request),
         true <- valid_authority?(authority),
         true <- authority == evidence.authority and authority == grant.authority,
         true <- Contract.id?(evidence.deployment_id) and evidence.deployment_id == grant.deployment_id,
         true <- grant.request === request,
         true <- is_nil(req.approved_fences) or authority in req.approved_fences,
         true <- evidence.isolation in [:embedded, :external],
         true <- is_nil(req.isolation) or evidence.isolation == req.isolation,
         :ok <- Requirements.satisfied?(%{req | approved_fences: nil}, evidence),
         true <- supports?(evidence.interfaces, request.operation.ref) do
      :ok
    else
      _ -> {:error, Error.new(:admission_denied)}
    end
  end
  def check(_, _, _, _), do: {:error, Error.new(:admission_denied)}

  defp valid_authority?(%{"authority_id" => id, "authority_epoch" => epoch} = a) when map_size(a) == 2,
    do: Contract.id?(id) and Contract.id?(epoch)
  defp valid_authority?(fence) when is_map(fence), do: Requirements.valid_fences?([fence])
  defp valid_authority?(_), do: false

  defp supports?(pairs, nil), do: OperationRef.valid_set?(pairs)
  defp supports?(pairs, pair), do: OperationRef.supported?(pairs, pair)
end
