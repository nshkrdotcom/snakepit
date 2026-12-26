defmodule Snakepit.Core.Deployment do
  @moduledoc """
  Pure compatibility over host-selected declarations. No mechanism registry.
  A plan confers no authority. Recheck actual deployment evidence at dispatch.
  """
  alias Snakepit.Core.{Contract, Error}

  defmodule Transport do
    @moduledoc "Transport selected for a deployment."
    @enforce_keys [:id, :shape, :requires, :resources, :representations]
    defstruct @enforce_keys
  end

  defmodule Custody do
    @moduledoc "Provider responsible for the execution lifetime."
    @enforce_keys [:id, :driver, :provides, :isolation]
    defstruct @enforce_keys
  end

  @enforce_keys [
    :id,
    :authority,
    :transport,
    :custody,
    :shape,
    :driver,
    :isolation,
    :resources,
    :representations
  ]
  defstruct @enforce_keys

  def plan(id, authority, %Transport{} = wire, %Custody{} = owner, needs) when is_map(needs) do
    with true <- Contract.id?(id) and Contract.id?(authority),
         true <- Enum.all?([wire.id, owner.id], &(is_atom(&1) and &1 not in [nil, true, false])),
         true <- wire.shape in [:endpoint, :one_shot, :local],
         true <- owner.driver in [:binding, :owner, :executor],
         true <-
           {wire.shape, owner.driver} in [
             {:endpoint, :binding},
             {:endpoint, :owner},
             {:one_shot, :owner},
             {:one_shot, :executor},
             {:local, :executor}
           ],
         true <- owner.isolation in [:embedded, :external],
         true <- wire.shape == :local == (owner.isolation == :embedded),
         true <- Map.keys(needs) -- [:isolation, :resources, :representations] == [],
         true <- Map.get(needs, :isolation, owner.isolation) == owner.isolation,
         true <- subset?(wire.requires, owner.provides),
         true <- subset?(Map.get(needs, :resources, []), wire.resources),
         true <- subset?(Map.get(needs, :representations, [:copy]), wire.representations) do
      {:ok,
       %__MODULE__{
         id: id,
         authority: authority,
         transport: wire.id,
         custody: owner.id,
         shape: wire.shape,
         driver: owner.driver,
         isolation: owner.isolation,
         resources: wire.resources,
         representations: wire.representations
       }}
    else
      _ -> {:error, Error.new(:incompatible_profile)}
    end
  end

  def plan(_, _, _, _, _), do: {:error, Error.new(:invalid_deployment)}

  defp subset?(required, offered) when is_list(required) and is_list(offered),
    do: Enum.all?(required ++ offered, &is_atom/1) and Enum.all?(required, &(&1 in offered))

  defp subset?(_, _), do: false
end
