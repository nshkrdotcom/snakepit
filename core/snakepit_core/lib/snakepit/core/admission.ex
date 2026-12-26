defmodule Snakepit.Core.Admission do
  @moduledoc """
  Pure final admission comparison. The backend supplies current trusted deployment
  evidence and a host decision over the actual request (including route, receiver,
  payload, requirements and attempt). Neither a peer claim nor a request ref is a
  grant. The backend must separately verify its approved dispatch table, resource
  ownership, capacity reservation and suitability before effects. No I/O here.
  """
  alias Snakepit.Core.{Catalog, Contract, Error, OperationRef, Principal, Request, Requirements}

  defmodule Evidence do
    @moduledoc "Facts used to decide admission for an invocation."
    @enforce_keys [:authority, :deployment_id, :bindings, :isolation]
    # Independently established host facts. No peer-supplied claims by default.
    defstruct @enforce_keys ++
                [capabilities: %{}, labels: %{}, profile: nil, environment_claims: %{}]
  end

  defmodule Access do
    @moduledoc "Attested subject and actual operation selected at this authority."
    @enforce_keys [:principal, :dispatch]
    defstruct @enforce_keys ++ [:binding_id, :deployment_id, :catalog_id]
  end

  defmodule Pending do
    @moduledoc "One bounded host-local policy lookup. Discard after expiry, revocation or fence change."
    @enforce_keys [:nonce, :revision, :request, :access, :authority, :deadline, :owner]
    defstruct @enforce_keys
  end

  defmodule Policy do
    @moduledoc """
    Async policy adapter outside the control loop. Reply with nonce, revision
    and denial or exact evidence/grant. Recheck owner, deadline, reservation,
    current policy revision, definition and fence before committing a dispatch.
    """
    @callback submit(pid(), %Snakepit.Core.Admission.Pending{}, pid()) ::
                :accepted | {:error, Snakepit.Core.Error.t()}
  end

  defmodule Grant do
    @moduledoc "Host-local exact authorization. Never a guest credential."
    @enforce_keys [:authority, :deployment_id, :request, :access]
    defstruct @enforce_keys
  end

  def access(%Principal{} = principal, %Catalog.Prepared{} = prepared) do
    %Access{
      principal: principal,
      dispatch: prepared.operation,
      binding_id: prepared.definition && prepared.definition.binding_id,
      deployment_id: prepared.deployment_id,
      catalog_id: prepared.catalog_id
    }
  end

  @doc "Dedicated VM-bound external guest only. Called after live fence and ownership checks."
  def local(
        %Request{scope: nil, operation: %Snakepit.Core.Invocation{ref: ref}} = request,
        authority,
        %Access{} = access,
        %Catalog{} = catalog
      ) do
    req = request.requirements || %Requirements{}

    with true <- access.principal == Principal.local() and valid_authority?(authority),
         true <- map_size(authority) == 5 and is_binary(authority["session_id"]),
         true <- access.catalog_id == catalog.id and access.deployment_id == catalog.deployment_id,
         true <- matches?(request.operation, access, catalog.deployment_id),
         {:ok, definition} <- Map.fetch(catalog.entries, ref),
         true <- definition.binding_id == access.binding_id,
         true <- req.isolation in [nil, :external],
         true <- is_nil(req.approved_fences) or authority in req.approved_fences do
      :ok
    else
      _ -> {:error, Error.new(:admission_denied)}
    end
  end

  def local(_, _, _, _), do: {:error, Error.new(:admission_denied)}

  def check(
        %Request{} = request,
        authority,
        %Access{} = access,
        %Evidence{} = evidence,
        %Grant{} = grant
      ) do
    req = request.requirements || %Requirements{}

    with :ok <- Request.validate(request),
         true <- valid_authority?(authority),
         true <- authority == evidence.authority and authority == grant.authority,
         true <-
           Contract.id?(evidence.deployment_id) and evidence.deployment_id == grant.deployment_id,
         true <- grant.request === request and grant.access === access,
         true <- Principal.valid?(access.principal),
         true <- matches?(request.operation, access, evidence.deployment_id),
         true <- is_nil(req.approved_fences) or authority in req.approved_fences,
         true <- evidence.isolation in [:embedded, :external],
         true <- is_nil(req.isolation) or evidence.isolation == req.isolation,
         :ok <- Requirements.satisfied?(%{req | approved_fences: nil}, evidence),
         true <- approved?(evidence.bindings, request.operation.ref, access.binding_id) do
      :ok
    else
      _ -> {:error, Error.new(:admission_denied)}
    end
  end

  def check(_, _, _, _, _), do: {:error, Error.new(:admission_denied)}

  defp matches?(
         %Snakepit.Core.Invocation{ref: ref},
         %Access{
           dispatch: %Snakepit.Core.Operation{ref: ref},
           deployment_id: id,
           catalog_id: pin
         },
         id
       ),
       do: Contract.id?(pin)

  defp matches?(
         %Snakepit.Core.Operation{ref: nil} = op,
         %Access{dispatch: op, binding_id: nil, deployment_id: nil, catalog_id: nil},
         _
       ),
       do: true

  defp matches?(_, _, _), do: false

  defp valid_authority?(%{"authority_id" => id, "authority_epoch" => epoch} = a)
       when map_size(a) == 2,
       do: Contract.id?(id) and Contract.id?(epoch)

  defp valid_authority?(fence) when is_map(fence), do: Requirements.valid_fences?([fence])
  defp valid_authority?(_), do: false

  # The deployment supplies a single concrete implementation for each pair.
  # Nil is reserved for separately authorized dynamic and control requests.
  defp approved?(bindings, nil, nil) when is_map(bindings), do: true

  defp approved?(bindings, ref, id) when is_map(bindings) and map_size(bindings) <= 4096 do
    OperationRef.valid?(ref) and Contract.id?(id) and Map.fetch(bindings, ref) == {:ok, id}
  end

  defp approved?(_, _, _), do: false
end
