defmodule Snakepit.Pool.Policy do
  @moduledoc "A pure selection policy. It owns no endpoint or resource lifetime."
  alias Snakepit.Core.Target
  @callback select([Target.t()], MapSet.t(), nil | {binary(), binary()}, non_neg_integer()) ::
              {:ok, Target.t(), non_neg_integer()} | :busy
end

defmodule Snakepit.Pool.RoundRobin do
  @moduledoc "Round robin among members not reserved by this pool. Endpoints arbitrate actual concurrency."
  @behaviour Snakepit.Pool.Policy
  alias Snakepit.Pool.Model

  @impl true
  def select(workers, busy, hint, cursor) do
    count = length(workers)
    found = Enum.find(0..(count - 1), fn offset ->
      worker = Enum.at(workers, rem(cursor + offset, count))
      not MapSet.member?(busy, Model.key(worker)) and
        (is_nil(hint) or Model.identity(worker) == hint)
    end)

    case found do
      nil -> :busy
      offset ->
        index = rem(cursor + offset, count)
        {:ok, Enum.at(workers, index), rem(index + 1, count)}
    end
  end
end

defmodule Snakepit.Pool.Model do
  @moduledoc """
  Pure, bounded admission and selection state. Queue entries are removed, never tombstoned.
  Active reservations are this coordinator's accounting; endpoint eligibility is a separate fact.
  Scopes carry endpoint identity, so restarting a pool needs no resource-affinity reconstruction.
  """
  alias Snakepit.Core.{Eligibility, Requirements, Scope, Target}
  defstruct [:workers, :max_active, :max_queue, :policy, catalog_index: %{}, cursor: 0, queue: [], active: %{}, eligibility: %{}, observe?: false, excluded_members: MapSet.new()]

  def new(workers, opts) when is_list(workers) and workers != [] do
    max_active = Keyword.get(opts, :max_active, length(workers))
    max_queue = Keyword.get(opts, :max_queue, 128)
    unless is_integer(max_active) and max_active > 0,
      do: raise(ArgumentError, "max_active must be positive")
    unless is_integer(max_queue) and max_queue >= 0,
      do: raise(ArgumentError, "max_queue must be nonnegative")
    unless Enum.all?(workers, &(match?(%Target{selector: {:worker, _}}, &1) and Target.validate(&1) == :ok)),
      do: raise(ArgumentError, "the initial pool accepts explicit worker targets")
    unless length(Enum.uniq_by(workers, &identity/1)) == length(workers),
      do: raise(ArgumentError, "pool member authority/worker identities must be unique")
    %__MODULE__{workers: workers, max_active: max_active, max_queue: max_queue,
      catalog_index: Keyword.get(opts, :catalog_index, %{}),
      policy: Keyword.get(opts, :policy, Snakepit.Pool.RoundRobin), observe?: Keyword.get(opts, :observe?, false)}
  end

  def key(%Target{} = t), do: {t.authority_id, t.selector, t.node}
  def identity(%Target{authority_id: authority, selector: {:worker, id}}), do: {authority, id}
  def hint(nil), do: nil
  def hint(%Scope{authority_id: authority, domain_id: id}), do: {authority, id}

  def offer(state, id, scope, requirements \\ nil, excluded \\ MapSet.new()) do
    affinity = hint(scope)
    cond do
      affinity != nil and not Enum.any?(state.workers, &(identity(&1) == affinity)) ->
        {:error, :scope_worker_unavailable, state}
      true ->
        # finish/2 drains every earlier admissible job. Remaining queued jobs are
        # blocked by capacity or affinity, so they must not hold an unrelated idle member.
        case reserve(state, id, affinity, requirements, excluded) do
          {:ok, next, target} -> {:dispatch, next, target}
          :busy -> enqueue(state, id, affinity, requirements, excluded)
        end
    end
  end

  defp enqueue(state, id, affinity, requirements, excluded) do
    if length(state.queue) < state.max_queue,
      do: {:queued, %{state | queue: state.queue ++ [{id, affinity, requirements, excluded}]}},
      else: {:error, :queue_full, state}
  end

  defp reserve(state, id, affinity, requirements, excluded) when map_size(state.active) < state.max_active do
    # Only exhausted targets enter the policy exclusion set. The endpoint
    # rechecks the negotiated lane and byte windows at dispatch.
    used = Enum.frequencies_by(Map.values(state.active), &key/1)
    busy = for {member, count} <- used,
      limit = (state.eligibility[member] || %Eligibility{}).max_in_flight,
      count >= limit, into: MapSet.new(), do: member
    candidates = Enum.filter(state.workers, fn target ->
      not MapSet.member?(excluded, key(target)) and
        (not is_nil(affinity) or (not MapSet.member?(state.excluded_members, key(target)) and suitable?(state, target, requirements)))
    end)
    selection = if candidates == [], do: :busy, else: state.policy.select(candidates, busy, affinity, state.cursor)
    case selection do
      {:ok, target, cursor} ->
        # The shell may choose another policy, but it may not invent a member or reuse a reservation.
        if target in candidates and not MapSet.member?(busy, key(target)) and
             (is_nil(affinity) or identity(target) == affinity) do
          {:ok, %{state | active: Map.put(state.active, id, target), cursor: cursor}, target}
        else
          raise ArgumentError, "selection policy violated membership or reservation"
        end
      :busy -> :busy
    end
  end
  defp reserve(_, _, _, _, _), do: :busy

  # Static host index maps catalog ID to the supported pairs. Structural events
  # carry a single pin. Stale or absent facts cannot authorize dispatch.
  defp suitable?(state, target, {requirements, {:contract, ref}}) do
    with %Eligibility{catalog_id: id} = facts when is_binary(id) <- state.eligibility[key(target)],
         %MapSet{} = pairs <- state.catalog_index[id] do
      MapSet.member?(pairs, ref) and Eligibility.selectable?(facts) and
        Requirements.satisfied?(requirements, facts) == :ok
    else
      _ -> false
    end
  end
  defp suitable?(%{observe?: false}, _target, {nil, _namespace}), do: true
  defp suitable?(state, target, {requirements, namespace}) do
    case Map.get(state.eligibility, key(target)) do
      %Eligibility{} = facts ->
        operations = facts.capabilities["operations"]
        compatible = case facts.capabilities["capability_schema"] do
          "snakepit.capabilities/1" -> is_map(operations) and operations[namespace] == true
          nil -> is_nil(facts.session_id)
          _ -> false
        end
        compatible and Eligibility.selectable?(facts) and Requirements.satisfied?(requirements, facts) == :ok
      _ -> false
    end
  end
  defp suitable?(%{observe?: false}, _target, nil), do: true
  defp suitable?(state, target, requirements) do
    case Map.get(state.eligibility, key(target)) do
      %Eligibility{} = facts -> Eligibility.selectable?(facts) and Requirements.satisfied?(requirements, facts) == :ok
      _ -> false
    end
  end

  def update_eligibility(state, target, snapshot) do
    %{state | eligibility: Map.put(state.eligibility, key(target), snapshot)}
  end
  def exclude_member(state, target), do: %{state | excluded_members: MapSet.put(state.excluded_members, key(target))}
  def refresh(state), do: drain(state, [])
  def reselect(state, id, requirements, excluded) do
    case reserve(remove(state, id), id, nil, requirements, excluded) do
      {:ok, next, target} -> {:ok, next, target}
      :busy -> :busy
    end
  end

  def remove(state, id) do
    %{state | queue: Enum.reject(state.queue, fn {key, _, _, _} -> key == id end),
      active: Map.delete(state.active, id)}
  end

  def finish(state, id), do: drain(remove(state, id), [])

  # First admissible queued call: a busy scoped worker does not block unrelated idle members.
  # Relative order for a particular worker is preserved.
  defp drain(state, dispatches) do
    found = Enum.find_value(state.queue, fn {id, affinity, requirements, excluded} ->
      case reserve(state, id, affinity, requirements, excluded) do
        {:ok, next, target} -> {id, next, target}
        :busy -> nil
      end
    end)
    case found do
      nil -> {state, Enum.reverse(dispatches)}
      {id, next, target} ->
        next = %{next | queue: Enum.reject(next.queue, fn {key, _, _, _} -> key == id end)}
        drain(next, [{id, target} | dispatches])
    end
  end
end
