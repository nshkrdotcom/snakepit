defmodule Snakepit.Runtime do
  @moduledoc """
  Host-owned, single-node runtime. Add this supervisor to the host tree explicitly.
  Each instance takes a registry name, an authority string, and named pools.
  A registry loss resets all dependent pools, while a single cohort loss is local.
  """
  use Supervisor
  alias Snakepit.Contract

  def start_link(opts) do
    registry = Keyword.get(opts, :registry, Snakepit.Runtime.Registry)
    authority = Keyword.fetch!(opts, :authority)
    pools = Keyword.get(opts, :pools, ["default"])

    limits = Keyword.get(opts, :limits, %Contract.Limits{})

    if Contract.Limits.valid?(limits) and is_atom(registry) and Contract.id?(authority) and
         is_list(pools) and
         Enum.all?(pools, &Contract.id?/1) and Enum.uniq(pools) == pools do
      Supervisor.start_link(__MODULE__, {registry, authority, pools, identity(), limits})
    else
      {:error, Contract.Error.new(:invalid_config)}
    end
  end

  def pool(registry, pool), do: via(registry, pool, :coordinator)
  @doc false
  def via(registry, pool, role), do: {:via, Registry, {registry, {pool, role}}}
  @doc false
  def identity, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  @impl true
  def init({registry, authority, pools, run, limits}) do
    children = [
      {Registry, keys: :unique, name: registry},
      {Snakepit.Runtime.Pools, {registry, authority, pools, run, limits}}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end

defmodule Snakepit.Runtime.Pools do
  @moduledoc false
  use Supervisor
  def start_link(args), do: Supervisor.start_link(__MODULE__, args)
  @impl true
  def init({registry, authority, pools, run, limits}) do
    children =
      Enum.map(pools, fn pool ->
        Supervisor.child_spec({Snakepit.Runtime.Unit, {registry, authority, pool, run, limits}},
          id: pool
        )
      end)

    Supervisor.init(children, strategy: :one_for_one)
  end
end

defmodule Snakepit.Runtime.Unit do
  @moduledoc false
  use Supervisor
  def start_link(args), do: Supervisor.start_link(__MODULE__, args)
  @impl true
  def init(args) do
    # Cohort resets retain its custodian. Custodian loss resets dependent cohort.
    Supervisor.init([{Snakepit.Runtime.Custodian, args}, {Snakepit.Runtime.Cohort, args}],
      strategy: :rest_for_one
    )
  end
end

defmodule Snakepit.Runtime.Cohort do
  @moduledoc """
  Dynamic children own worker incarnations and transport resources. A separate
  task supervisor owns bounded short-lived execution, callback and cleanup
  effects. Loss of either infrastructure or coordinator fences the entire cohort.
  """
  use Supervisor
  def start_link(args), do: Supervisor.start_link(__MODULE__, args)
  @impl true
  def init({registry, _authority, pool, _run, _limits} = args) do
    children = [
      {DynamicSupervisor,
       strategy: :one_for_one, name: Snakepit.Runtime.via(registry, pool, :workers)},
      {Task.Supervisor, name: Snakepit.Runtime.via(registry, pool, :operations)},
      {Snakepit.Pool.Coordinator, args}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end
end

defmodule Snakepit.Runtime.Custodian do
  @moduledoc """
  Owner of this pool's future durable launch/reclamation obligations. Starting the
  skeleton reserves no OS resources. An external provider must implement durable
  intent, instance-exclusive containment and exact absence evidence before launch
  is enabled. An in-memory map is insufficient evidence after VM death.
  """
  use GenServer

  def start_link({registry, _authority, pool, _run, _limits} = args) do
    GenServer.start_link(__MODULE__, args, name: Snakepit.Runtime.via(registry, pool, :custodian))
  end

  @impl true
  def init({_registry, authority, pool, run, _limits}),
    do: {:ok, %{authority: authority, pool: pool, run: run}}

  @impl true
  def handle_call({:reserve, spec}, _from, state),
    do: {:reply, Snakepit.Profiles.LocalOwned.reserve(spec), state}
end
