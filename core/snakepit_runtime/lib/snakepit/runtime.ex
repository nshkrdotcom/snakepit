defmodule Snakepit.Runtime.Ref do
  @moduledoc "Restart-stable effect-local composition identity; never serialized."
  @enforce_keys [:authority_id, :registry]
  defstruct [:authority_id, :registry]
end

defmodule Snakepit.Runtime do
  @moduledoc """
  Host-owned composition root. One Registry resolves authority/selector pairs on this node.
  Registry loss restarts the dependent children; one endpoint or pool crash does not restart siblings.
  An owned endpoint and its custodian restart together, independently of pools.
  """
  use Supervisor
  alias Snakepit.Worker.Lifecycle.Provider

  def start_link(opts),
    do: Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  def ref(opts \\ []),
    do: %Snakepit.Runtime.Ref{
      authority_id: Keyword.get(opts, :authority_id, "snakepit"),
      registry: Keyword.get(opts, :registry, Snakepit.Registry)
    }

  @impl true
  def init(opts) do
    Snakepit.Config.validate!(opts)

    {stores, blocked} =
      Enum.map_reduce(Keyword.get(opts, :lifecycle_stores, []), %{}, fn store, blocked ->
        case reconcile(store) do
          {:ok, ready} -> {ready, blocked}
          {:blocked, held, reason} -> {held, Map.put(blocked, store[:id], reason)}
        end
      end)

    # Keep the entire store inventory even when every desired slot was removed.
    available =
      Enum.reject(Keyword.get(opts, :workers, []), fn worker ->
        Map.has_key?(blocked, get_in(worker, [:lifecycle, :store]))
      end)

    opts = Keyword.merge(opts, lifecycle_stores: stores, workers: available)
    # This supervisor owns the slot fence through Registry restarts. The
    # provider inventory remains authoritative across supervisor loss.
    slots = :ets.new(:custody_slots, [:set, :public])

    children = [
      {Registry,
       keys: :unique,
       meta: [custody_quarantine: blocked, custody_slots: slots],
       name: Keyword.get(opts, :registry, Snakepit.Registry)},
      {Snakepit.Runtime.Children, opts}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  # Store ambiguity fences every dependent slot. No automatic retry,
  # marker deletion or speculative reuse on the same boot.
  defp reconcile(store) do
    reconcile_locked(Keyword.put_new(store, :provider_options, []))
  catch
    _, _ -> {:blocked, store, :acquisition_failed}
  end

  defp reconcile_locked(store) do
    opts = store[:provider_options]
    provider = store[:provider]

    with true <- Provider.authority?(opts),
         :ok <- provider.reconcile(opts) do
      {:ok, store}
    else
      _ -> {:blocked, store, :custody_unresolved}
    end
  catch
    _, _ -> {:blocked, store, :reconciliation_failed}
  end
end

defmodule Snakepit.Runtime.Children do
  @moduledoc false
  use Supervisor
  alias Snakepit.Core.Catalog
  alias Snakepit.Worker.Endpoint

  def start_link(opts),
    do:
      Supervisor.start_link(__MODULE__, opts,
        name:
          {:via, Registry, {Keyword.get(opts, :registry, Snakepit.Registry), :runtime_children}}
      )

  @impl true
  def init(opts) do
    authority = Keyword.get(opts, :authority_id, "snakepit")
    registry = Keyword.get(opts, :registry, Snakepit.Registry)

    workers =
      for worker <- Keyword.get(opts, :workers, []) do
        id = Keyword.fetch!(worker, :id)

        options =
          worker
          |> Keyword.put(:authority_id, authority)
          |> Keyword.put(:name, via(registry, authority, :worker, id, Endpoint))
          |> Keyword.put_new(:telemetry_sink, &:telemetry.execute/3)

        spec =
          case Keyword.get(worker, :lifecycle) do
            nil ->
              Supervisor.child_spec({Endpoint, options}, id: {:worker, id})

            lifecycle ->
              store_id = Keyword.fetch!(lifecycle, :store)

              store =
                Enum.find(
                  Keyword.fetch!(opts, :lifecycle_stores),
                  &(Keyword.fetch!(&1, :id) == store_id)
                )

              owned =
                store
                |> Keyword.delete(:id)
                |> Keyword.merge(Keyword.delete(lifecycle, :store))
                |> Keyword.put(
                  :custodian_name,
                  via(registry, authority, :custodian, id, Snakepit.Worker.Lifecycle)
                )
                |> Keyword.put(:endpoint, Keyword.delete(options, :lifecycle))

              Supervisor.child_spec({Snakepit.Worker.Owned, owned}, id: {:worker, id})
          end

        start_boundary(spec, registry, authority, :worker, id)
      end

    # Build once per topology. Notifications carry only the immutable catalog ID.
    index =
      Enum.reduce(Keyword.get(opts, :workers, []), %{}, fn worker, index ->
        case worker[:catalog] do
          nil ->
            index

          catalog ->
            index_catalog(index, catalog)
        end
      end)

    index = Map.new(index, fn {id, bindings} -> {id, MapSet.new(Map.keys(bindings))} end)

    pools =
      for pool <- Keyword.get(opts, :pools, []) do
        id = Keyword.fetch!(pool, :id)
        adapter = Keyword.get(pool, :implementation, Snakepit.Pool)

        targets = Snakepit.Config.pool_targets(Keyword.fetch!(pool, :workers), authority)

        options =
          pool
          |> Keyword.delete(:implementation)
          |> Keyword.put(:workers, targets)
          |> Keyword.put_new(:catalog_index, index)
          |> Keyword.put(:executor, Snakepit.Executor)
          |> Keyword.put(:executor_options, runtime: Snakepit.Runtime.ref(opts))
          |> Keyword.put_new(:telemetry_sink, &:telemetry.execute/3)
          |> Keyword.put(:name, via(registry, authority, :pool, id, adapter))

        Supervisor.child_spec({adapter, options}, id: {:pool, id})
        |> start_boundary(registry, authority, :pool, id)
      end

    Supervisor.init(workers ++ pools, strategy: :one_for_one)
  end

  defp index_catalog(index, catalog) do
    bindings = Catalog.bindings(catalog)

    Map.update(index, catalog.id, bindings, fn
      ^bindings -> bindings
      _ -> raise ArgumentError, "conflicting catalog binding evidence"
    end)
  end

  defp start_boundary(spec, registry, authority, kind, id) do
    %{
      spec
      | start:
          {Snakepit.Runtime.Start, :start_link, [spec.start, registry, {authority, kind, id}]}
    }
  end

  defp via(registry, authority, kind, id, adapter),
    do: {:via, Registry, {registry, {authority, kind, id}, adapter}}
end

defmodule Snakepit.Config do
  @moduledoc "Pure validation of the initial composition's explicit topology."
  alias Snakepit.Core.{Contract, Target}
  alias Snakepit.Worker.Endpoint

  def validate!(opts) do
    keys!(opts, [
      :name,
      :registry,
      :authority_id,
      :workers,
      :pools,
      :lifecycle_stores,
      :allow_shared_workers
    ])

    unless is_boolean(Keyword.get(opts, :allow_shared_workers, false)),
      do: raise(ArgumentError, "invalid shared-worker policy")

    authority = Keyword.get(opts, :authority_id, "snakepit")

    unless Contract.id?(authority),
      do: raise(ArgumentError, "authority_id must be a bounded string")

    workers = Keyword.get(opts, :workers, [])
    pools = Keyword.get(opts, :pools, [])
    stores = Keyword.get(opts, :lifecycle_stores, [])

    unless Enum.all?([workers, pools, stores], &is_list/1),
      do: raise(ArgumentError, "invalid topology collections")

    store_ids = validate_stores!(stores)
    ids = validate_ids!(workers, pools)

    validate_intents!(workers)

    validate_workers!(workers, authority, store_ids)

    Enum.each(pools, fn pool ->
      validate_pool!(pool, ids, authority)
    end)

    validate_sharing!(opts, pools, authority)

    :ok
  end

  @doc false
  def pool_targets(members, authority) do
    Enum.map(members, fn
      id when is_binary(id) -> Snakepit.worker(id, authority_id: authority)
      member -> member
    end)
  end

  defp validate_stores!(stores) do
    Enum.each(
      stores,
      &keys!(&1, [
        :id,
        :provider,
        :provider_options,
        :shutdown_timeout_ms,
        :start_timeout,
        :max_restarts,
        :max_seconds
      ])
    )

    store_ids = Enum.map(stores, &Keyword.fetch!(&1, :id))

    unless Enum.all?(store_ids, &Contract.id?/1) and Enum.uniq(store_ids) == store_ids,
      do: raise(ArgumentError, "lifecycle store identities must be unique bounded strings")

    Enum.each(stores, &Keyword.fetch!(&1, :provider))
    store_ids
  end

  defp validate_ids!(workers, pools) do
    ids = Enum.map(workers, &Keyword.fetch!(&1, :id))
    pool_ids = Enum.map(pools, &Keyword.fetch!(&1, :id))

    unless Enum.all?(ids ++ pool_ids, &Contract.id?/1),
      do: raise(ArgumentError, "ids must be bounded strings")

    unless Enum.uniq(ids) == ids and Enum.uniq(pool_ids) == pool_ids,
      do: raise(ArgumentError, "worker and pool identities must be unique within their role")

    ids
  end

  defp validate_intents!(workers) do
    owned_ids =
      for worker <- workers, lifecycle = Keyword.get(worker, :lifecycle), not is_nil(lifecycle) do
        intent = Keyword.fetch!(lifecycle, :intent)

        unless is_map(intent) and Contract.id?(Map.get(intent, :id)),
          do: raise(ArgumentError, "owned intent needs a bounded identity")

        intent.id
      end

    unless Enum.uniq(owned_ids) == owned_ids,
      do: raise(ArgumentError, "owned intent identities must be unique across the topology")
  end

  defp validate_workers!(workers, authority, store_ids) do
    Enum.each(workers, fn worker ->
      if worker[:admission_policy] == :local_catalog,
        do: raise(ArgumentError, "local approval is reserved for dedicated Sub Direct")

      endpoint = worker |> Keyword.delete(:lifecycle) |> Keyword.put(:authority_id, authority)

      unless Endpoint.validate_options(endpoint) == :ok,
        do: raise(ArgumentError, "invalid worker configuration")

      if lifecycle = Keyword.get(worker, :lifecycle) do
        validate_lifecycle!(lifecycle, store_ids)
      end
    end)
  end

  defp validate_lifecycle!(lifecycle, store_ids) do
    unless Keyword.fetch!(lifecycle, :store) in store_ids,
      do: raise(ArgumentError, "owned worker needs an explicitly declared lifecycle store")

    unless Keyword.keyword?(lifecycle) and
             match?({:ok, _}, Keyword.validate(lifecycle, [:store, :intent, :start_timeout])),
           do:
             raise(
               ArgumentError,
               "provider and recovery options belong to the lifecycle store"
             )
  end

  defp validate_pool!(pool, ids, authority) do
    implementation = Keyword.get(pool, :implementation, Snakepit.Pool)

    validate_implementation!(implementation)

    if implementation == Snakepit.Pool do
      keys!(pool, [
        :id,
        :workers,
        :implementation,
        :max_active,
        :max_queue,
        :policy,
        :catalog_index,
        :telemetry_sink
      ])
    end

    members = Keyword.fetch!(pool, :workers)

    unless is_list(members) and members != [],
      do: raise(ArgumentError, "a pool needs explicit members")

    validate_members!(members, ids)

    if implementation == Snakepit.Pool do
      targets = pool_targets(members, authority)

      model = Snakepit.Pool.Model

      unless Code.ensure_loaded?(model) and
               function_exported?(model, :new, 2),
             do: raise(ArgumentError, "configured pool requires the snakepit_pool application")

      model.new(targets, pool)
    end
  end

  defp validate_sharing!(opts, pools, authority) do
    memberships =
      for pool <- pools, member <- Keyword.fetch!(pool, :workers) do
        case member do
          id when is_binary(id) -> {authority, id, :local}
          %Target{authority_id: a, selector: {:worker, id}, node: node} -> {a, id, node}
          _ -> raise ArgumentError, "pool members must be worker targets"
        end
      end

    unless Keyword.get(opts, :allow_shared_workers, false) or
             Enum.uniq(memberships) == memberships,
           do: raise(ArgumentError, "shared workers require explicit allow_shared_workers: true")
  end

  defp validate_implementation!(implementation) do
    unless is_atom(implementation) and implementation not in [nil, true, false] and
             Code.ensure_loaded?(implementation) and
             Enum.all?(
               [
                 child_spec: 1,
                 start_link: 1,
                 invoke: 3,
                 open_scope: 3,
                 close_scope: 3,
                 release: 4
               ],
               fn {callback, arity} -> function_exported?(implementation, callback, arity) end
             ),
           do:
             raise(
               ArgumentError,
               "configured pool implementation is unavailable or unsupported"
             )
  end

  defp validate_members!(members, ids) do
    Enum.each(members, fn
      id when is_binary(id) ->
        unless id in ids, do: raise(ArgumentError, "unknown pool member #{id}")

      %Target{} = target ->
        case Target.validate(target) do
          :ok -> :ok
          _ -> raise ArgumentError, "invalid explicit target"
        end

      _ ->
        raise ArgumentError, "pool member must be an id or Target"
    end)
  end

  defp keys!(opts, allowed) do
    unless Keyword.keyword?(opts) and match?({:ok, _}, Keyword.validate(opts, allowed)),
      do: raise(ArgumentError, "invalid, duplicate or unknown configuration keys")
  end
end

defmodule Snakepit.Runtime.Start do
  @moduledoc false
  alias Snakepit.Core.Error

  # Retain the unavailable child specification. An owned startup timeout may
  # follow OS launch. Refuse restart until a new reconciliation clears the slot.
  def start_link({module, function, arguments}, registry, key) do
    {:ok, slots} = Registry.meta(registry, :custody_slots)

    if :ets.member(slots, key),
      do: :ignore,
      else: start_available(module, function, arguments, registry, key)
  end

  defp start_available(module, function, arguments, registry, key) do
    result =
      try do
        apply(module, function, arguments)
      rescue
        _ -> {:error, Error.new(:component_start_failed)}
      catch
        _, _ -> {:error, Error.new(:component_start_failed)}
      end

    case result do
      {:ok, pid} = result when is_pid(pid) ->
        Registry.delete_meta(registry, {:start_error, key})
        result

      {:ok, pid, _info} = result when is_pid(pid) ->
        Registry.delete_meta(registry, {:start_error, key})
        result

      {:error, %Error{} = error} ->
        unavailable(registry, key, error, module)

      {:error, _reason} ->
        unavailable(
          registry,
          key,
          Error.new(
            :component_start_failed,
            "Component did not start; no execution authority was published"
          ),
          module
        )

      :ignore ->
        unavailable(registry, key, Error.new(:component_not_started), module)
    end
  end

  defp unavailable(registry, key, error, module) do
    code =
      if is_atom(error.code) or (is_binary(error.code) and byte_size(error.code) <= 128),
        do: error.code,
        else: :component_start_failed

    bounded =
      Error.new(
        code,
        "Configured component is unavailable; inspect its binding or lifecycle provider"
      )

    Registry.put_meta(registry, {:start_error, key}, bounded)

    if module == Snakepit.Worker.Owned do
      {:ok, slots} = Registry.meta(registry, :custody_slots)
      :ets.insert(slots, {key, :unresolved})
    end

    :ignore
  end
end
