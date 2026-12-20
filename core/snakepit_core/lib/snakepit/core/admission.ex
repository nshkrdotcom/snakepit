defmodule Snakepit.Core.Admission do
  @moduledoc """
  Pure dispatch check. The executor supplies the current authority and trusted
  deployment evidence separately from a fresh host permission. Never derive
  permission from a peer advertisement. Availability and resource ownership
  remain independent gates at the backend.
  """
  alias Snakepit.Core.{Contract, Error, Requirements}

  defmodule Evidence do
    @enforce_keys [:authority, :deployment_id, :interfaces, :isolation]
    defstruct @enforce_keys
  end

  defmodule Grant do
    @enforce_keys [:authority, :deployment_id, :contract]
    defstruct @enforce_keys
  end

  def check(%Requirements{} = req, authority, %Evidence{} = evidence, %Grant{} = grant) do
    with :ok <- Requirements.validate(req),
         true <- valid_authority?(authority),
         true <- authority == evidence.authority and authority == grant.authority,
         true <- Contract.id?(evidence.deployment_id) and evidence.deployment_id == grant.deployment_id,
         true <- grant.contract == req.contract,
         true <- is_nil(req.approved_fences) or authority in req.approved_fences,
         true <- evidence.isolation in [:embedded, :external],
         true <- is_nil(req.isolation) or evidence.isolation == req.isolation,
         true <- supports?(evidence.interfaces, req.contract) do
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

  defp supports?(_, nil), do: true
  defp supports?(interfaces, %{"operation_id" => op, "interface_id" => interface}),
    do: is_map(interfaces) and Map.get(interfaces, op) == interface
end
