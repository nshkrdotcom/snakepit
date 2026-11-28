defmodule Snakepit.Pool.Model do
  @moduledoc """
  Pure local admission machine. All effects are correlated with a pool epoch and
  immutable worker route. Dispatch means that execution may have happened.
  A retiring slot cannot be provisioned again until its custodian confirms gone.
  The caller supplies local monotonic time and fresh scope/launch identities.
  """
  alias Snakepit.Contract
  alias Snakepit.Contract.{Limits, Operation, Outcome, Request, Route, Scope}
  alias Snakepit.Value

  @enforce_keys [:authority, :pool, :epoch, :limits]
  defstruct [
    :authority,
    :pool,
    :epoch,
    :limits,
    workers: %{},
    scopes: %{},
    pending: [],
    pending_bytes: 0,
    sequence: 0
  ]

  @type t :: %__MODULE__{
          authority: binary(),
          pool: binary(),
          epoch: binary(),
          limits: Limits.t(),
          workers: map(),
          scopes: map(),
          pending: list(),
          pending_bytes: non_neg_integer(),
          sequence: non_neg_integer()
        }
  @type attempt :: binary()
  @type event ::
          :tick
          | {:open | :close | :owner_down, Scope.t()}
          | {:submit, Request.t()}
          | {:cancel, binary()}
          | {:provision | :lost | :gone, Route.t()}
          | {:ready, Route.t(),
             %{dialects: %{binary() => [pos_integer()]}, capabilities: [binary()]}}
          | {:completed, Route.t(), attempt(), Outcome.t()}
          | {:cleaned, Route.t(), attempt(), Scope.t()}
  @type effect ::
          {:dispatch, Route.t(), attempt(), Request.t()}
          | {:cleanup, Route.t(), attempt(), Scope.t()}
          | {:closed, Scope.t()}
          | {:retire, Route.t()}
          | {:reply, binary(), Outcome.t()}
          | {:open_error, atom()}
          | {:submission_error, Outcome.t()}
  @spec new(binary(), binary(), binary(), Limits.t()) :: t()
  def new(authority, pool, epoch, limits \\ %Limits{}) do
    %__MODULE__{authority: authority, pool: pool, epoch: epoch, limits: limits}
  end

  @doc "Apply one event, expiring existing work first. Effects appear in commit order."
  @spec step(t(), event(), integer()) :: {t(), [effect()]}
  def step(%__MODULE__{} = model, event, now) when is_integer(now) do
    {model, expired} = expire(model, now)
    {model, effects} = apply_event(model, event, now)
    {model, cleanups} = schedule_cleanup(model)
    {model, admitted} = schedule_pending(model)
    {model, expired ++ effects ++ cleanups ++ admitted}
  end

  defp apply_event(m, {:open, %Scope{} = s}, _) do
    cond do
      not Contract.scope?(s) or not local?(m, s) -> {m, [{:open_error, :stale_scope}]}
      Map.has_key?(m.scopes, s.id) -> {m, [{:open_error, :duplicate_scope}]}
      map_size(m.scopes) >= m.limits.max_scopes -> {m, [{:open_error, :scope_limit}]}
      true -> {put_scope(m, s.id, %{scope: s, phase: :open, route: nil}), []}
    end
  end

  defp apply_event(m, {:provision, %Route{} = route}, _) do
    if Contract.route?(route) and local?(m, route) and not Map.has_key?(m.workers, route.slot) and
         map_size(m.workers) < m.limits.max_workers do
      {put_worker(m, %{
         route: route,
         phase: :starting,
         lease: nil,
         capabilities: [],
         dialects: %{}
       }), []}
    else
      {m, []}
    end
  end

  defp apply_event(m, {:ready, %Route{} = route, profile}, _) do
    case Map.get(m.workers, route.slot) do
      %{route: ^route, phase: :starting} = worker ->
        if profile?(profile) do
          {put_worker(m, %{
             worker
             | phase: :ready,
               capabilities: profile.capabilities,
               dialects: profile.dialects
           }), []}
        else
          retire(m, worker, :incompatible_profile)
        end

      _ ->
        {m, []}
    end
  end

  defp apply_event(m, {:submit, %Request{} = r}, now) do
    case validate_request(m, r, now) do
      {:ok, charge} ->
        # A newly submitted request follows older eligible requests. Queue ceilings apply
        # only when the current request will actually wait.
        can_dispatch = eligible_worker(m, r) != nil

        full =
          length(m.pending) >= m.limits.max_pending or
            m.pending_bytes + charge > m.limits.max_pending_bytes

        if full and not can_dispatch do
          reject(m, r.id, :queue_full)
        else
          {enqueue(m, %{request: r, charge: charge}), []}
        end

      # Duplicate submission is answered at the submit boundary, never the prior
      # accepted request's waiter indexed by id.
      {:error, :duplicate_request} ->
        {m, [{:submission_error, Outcome.failure(:rejected, :duplicate_request)}]}

      {:error, code} ->
        reject(m, r.id, code)
    end
  end

  defp apply_event(m, {:cancel, id}, _), do: cancel_request(m, id, :cancelled)

  defp apply_event(m, {:completed, %Route{} = route, attempt, %Outcome{} = result}, _) do
    case Map.get(m.workers, route.slot) do
      %{route: ^route, phase: :ready, lease: %{kind: :request, attempt: ^attempt, request: r}} = w ->
        case result do
          %Outcome{status: :completed, value: value, error: nil} ->
            if valid_result?(m, r, route, value) do
              {put_worker(m, %{w | lease: nil}), [{:reply, r.id, result}]}
            else
              retire(m, w, :invalid_receipt)
            end

          %Outcome{status: :completed, value: nil, error: %Snakepit.Contract.Error{} = err} ->
            if Snakepit.Contract.Error.valid_guest?(err, value_limits(m)) do
              {put_worker(m, %{w | lease: nil}), [{:reply, r.id, result}]}
            else
              retire(m, w, :invalid_receipt)
            end

          _ ->
            retire(m, w, :uncertain_delivery)
        end

      _ ->
        {m, []}
    end
  end

  defp apply_event(m, {:close, %Scope{} = s}, _), do: begin_close(m, s, false)
  defp apply_event(m, {:owner_down, %Scope{} = s}, _), do: begin_close(m, s, true)

  defp apply_event(m, {:cleaned, %Route{} = route, token, %Scope{} = s}, _) do
    case Map.get(m.workers, route.slot) do
      %{route: ^route, phase: :ready, lease: %{kind: :cleanup, attempt: ^token, scope: ^s}} = w ->
        {m |> put_worker(%{w | lease: nil}) |> drop_scope(s.id), [{:closed, s}]}

      _ ->
        {m, []}
    end
  end

  defp apply_event(m, {:lost, %Route{} = route}, _) do
    case Map.get(m.workers, route.slot) do
      %{route: ^route} = w -> retire(m, w, :worker_lost)
      _ -> {m, []}
    end
  end

  defp apply_event(m, {:gone, %Route{} = route}, _) do
    case Map.get(m.workers, route.slot) do
      %{route: ^route} = worker ->
        # An observed, exact absence may precede the worker DOWN message.
        {m, effects} = retire(m, worker, :worker_lost)
        effects = Enum.reject(effects, &(&1 == {:retire, route}))
        scopes = Enum.filter(Map.values(m.scopes), &(&1.route == route))
        m = Enum.reduce(scopes, m, fn s, acc -> drop_scope(acc, s.scope.id) end)

        {%{m | workers: Map.delete(m.workers, route.slot)},
         effects ++ Enum.map(scopes, &{:closed, &1.scope})}

      _ ->
        {m, []}
    end
  end

  defp apply_event(m, :tick, _), do: {m, []}

  defp validate_request(m, r, now) do
    op = r.operation

    cond do
      not Contract.id?(r.id) ->
        {:error, :invalid_request}

      active?(m, r.id) ->
        {:error, :duplicate_request}

      not is_integer(r.deadline_ms) ->
        {:error, :invalid_request}

      r.deadline_ms <= now ->
        {:error, :deadline}

      not match?(%Operation{}, op) ->
        {:error, :invalid_operation}

      not (Contract.id?(op.dialect) and Contract.id?(op.opcode) and is_integer(op.version) and
               op.version in 1..2_147_483_647) ->
        {:error, :invalid_operation}

      not is_integer(r.bytes) or r.bytes < 0 ->
        {:error, :invalid_size}

      not capabilities?(r.requires) ->
        {:error, :invalid_capabilities}

      not open_scope?(m, r.scope) ->
        {:error, :stale_scope}

      unsupported?(m, r) ->
        {:error, :unsupported_capability}

      true ->
        measure_request(m, r)
    end
  end

  defp measure_request(m, r) do
    case Value.estimated_bytes(r.operation.payload, value_limits(m)) do
      {:ok, size} ->
        overhead =
          byte_size(r.id) + byte_size(r.operation.dialect) + byte_size(r.operation.opcode) +
            Enum.sum(Enum.map(r.requires, &byte_size/1)) + 16

        scope_bytes =
          case r.scope do
            nil -> 0
            s -> Enum.sum(Enum.map([s.id, s.pool, s.authority, s.epoch], &byte_size/1))
          end

        size = max(size + overhead + scope_bytes, r.bytes)

        cond do
          size > m.limits.max_request_bytes ->
            {:error, :request_limit}

          not Value.scoped?(r.operation.payload, r.scope, scope_route(m, r.scope)) ->
            {:error, :stale_handle}

          true ->
            {:ok, size}
        end

      {:error, error} ->
        {:error, error.code}
    end
  end

  defp profile?(%{dialects: dialects, capabilities: caps})
       when is_map(dialects) and map_size(dialects) in 1..32 do
    capabilities?(caps) and
      Enum.all?(dialects, fn {name, versions} ->
        Contract.id?(name) and versions?(versions, 32) and versions != []
      end)
  end

  defp profile?(_), do: false
  defp versions?([], _), do: true

  defp versions?([v | rest], n) when is_integer(v) and v in 1..2_147_483_647 and n > 0,
    do: versions?(rest, n - 1)

  defp versions?(_, _), do: false
  defp capabilities?(caps) when is_list(caps), do: valid_caps?(caps, 32)
  defp capabilities?(_), do: false
  defp valid_caps?([], _), do: true

  defp valid_caps?([cap | rest], left) when left > 0,
    do: Contract.id?(cap) and valid_caps?(rest, left - 1)

  defp valid_caps?(_, _), do: false

  defp open_scope?(_, nil), do: true

  defp open_scope?(m, %Scope{} = s),
    do: match?(%{scope: ^s, phase: :open}, Map.get(m.scopes, s.id))

  defp open_scope?(_, _), do: false
  defp scope_route(_, nil), do: nil
  defp scope_route(m, s), do: m.scopes[s.id].route

  defp valid_result?(m, r, route, value) do
    Value.validate(value, value_limits(m)) == :ok and Value.scoped?(value, r.scope, route)
  end

  defp value_limits(m),
    do: [
      max_bytes: m.limits.max_request_bytes,
      max_depth: m.limits.max_depth,
      max_items: m.limits.max_items
    ]

  defp local?(m, x), do: {m.authority, m.pool, m.epoch} == {x.authority, x.pool, x.epoch}

  defp enqueue(m, row),
    do: %{m | pending: m.pending ++ [row], pending_bytes: m.pending_bytes + row.charge}

  defp active?(m, id) do
    Enum.any?(m.pending, &(&1.request.id == id)) or
      Enum.any?(m.workers, fn {_, w} ->
        match?(%{kind: :request, request: %{id: ^id}}, w.lease)
      end)
  end

  defp supports?(worker, request) do
    request.operation.version in Map.get(worker.dialects, request.operation.dialect, []) and
      Enum.all?(request.requires, &(&1 in worker.capabilities))
  end

  defp unsupported?(m, request) do
    case scope_route(m, request.scope) do
      %Route{} = bound ->
        not supports?(Map.fetch!(m.workers, bound.slot), request)

      nil ->
        # A partially booted pool has not negotiated all its workers yet.
        ready = Map.values(m.workers)

        ready != [] and Enum.all?(ready, &(&1.phase == :ready)) and
          not Enum.any?(ready, &supports?(&1, request))
    end
  end

  defp eligible_worker(m, r) do
    bound = scope_route(m, r.scope)

    m.workers
    |> Enum.sort_by(fn {slot, _} -> slot end)
    |> Enum.find_value(fn {_, w} ->
      if w.phase == :ready and w.lease == nil and (bound == nil or bound == w.route) and
           supports?(w, r),
         do: w
    end)
  end

  defp schedule_pending(m) do
    rows = m.pending

    Enum.reduce(rows, {%{m | pending: [], pending_bytes: 0}, []}, fn row, {acc, effects} ->
      r = row.request

      case eligible_worker(acc, r) do
        nil ->
          if unsupported?(acc, r) do
            {acc,
             effects ++ [{:reply, r.id, Outcome.failure(:rejected, :unsupported_capability)}]}
          else
            {enqueue(acc, row), effects}
          end

        worker ->
          {acc, attempt} = token(acc)

          acc =
            if r.scope do
              entry = Map.fetch!(acc.scopes, r.scope.id)
              put_scope(acc, r.scope.id, %{entry | route: worker.route})
            else
              acc
            end

          w = %{worker | lease: %{kind: :request, attempt: attempt, request: r}}
          {put_worker(acc, w), effects ++ [{:dispatch, w.route, attempt, r}]}
      end
    end)
  end

  defp cancel_request(m, id, code) do
    {m, rejected} = reject_pending(m, &(&1.id == id), code)

    case Enum.find_value(m.workers, fn {_, w} ->
           if match?(%{kind: :request, request: %{id: ^id}}, w.lease), do: w
         end) do
      nil ->
        {m, rejected}

      w ->
        {m, effects} = retire(m, w, code)
        {m, rejected ++ effects}
    end
  end

  defp reject_pending(m, predicate, code) do
    {drop, keep} = Enum.split_with(m.pending, &predicate.(&1.request))
    effects = Enum.map(drop, &{:reply, &1.request.id, Outcome.failure(:rejected, code)})

    {%{m | pending: keep, pending_bytes: m.pending_bytes - Enum.sum(Enum.map(drop, & &1.charge))},
     effects}
  end

  defp expire(m, now) do
    {m, rejected} = reject_pending(m, &(&1.deadline_ms <= now), :deadline)

    Enum.reduce(m.workers, {m, rejected}, fn
      {_, %{phase: :ready, lease: %{kind: :request, request: %{deadline_ms: d}}} = w},
      {acc, effects}
      when d <= now ->
        {acc, added} = retire(acc, w, :deadline)
        {acc, effects ++ added}

      _, acc ->
        acc
    end)
  end

  defp begin_close(m, s, abort?) do
    case Map.get(m.scopes, s.id) do
      %{scope: ^s, route: nil} ->
        {m, rejected} = reject_pending(m, &(&1.scope == s), :scope_closed)
        {drop_scope(m, s.id), rejected ++ [{:closed, s}]}

      %{scope: ^s, phase: phase, route: route} = entry when phase in [:open, :closing] ->
        {m, rejected} = reject_pending(m, &(&1.scope == s), :scope_closed)
        w = m.workers[route.slot]

        if abort? and match?(%{kind: :request, request: %{scope: ^s}}, w.lease) do
          {m, effects} = retire(m, w, :owner_down)
          {m, rejected ++ effects}
        else
          {put_scope(m, s.id, %{entry | phase: :closing}), rejected}
        end

      _ ->
        {m, []}
    end
  end

  defp schedule_cleanup(m) do
    m.scopes
    |> Enum.sort_by(fn {id, _} -> id end)
    |> Enum.reduce({m, []}, fn
      {_, %{phase: :closing, scope: s, route: route}}, {acc, effects} ->
        case Map.get(acc.workers, route.slot) do
          %{route: ^route, phase: :ready, lease: nil} = w ->
            {acc, token} = token(acc)
            w = %{w | lease: %{kind: :cleanup, attempt: token, scope: s}}
            {put_worker(acc, w), effects ++ [{:cleanup, route, token, s}]}

          _ ->
            {acc, effects}
        end

      _, acc ->
        acc
    end)
  end

  defp retire(m, %{phase: :retiring}, _), do: {m, []}

  defp retire(m, w, reason) do
    active =
      case w.lease do
        %{kind: :request, request: r} -> [{:reply, r.id, Outcome.failure(:unknown, reason)}]
        _ -> []
      end

    m = put_worker(m, %{w | phase: :retiring})
    affected = for {_, s} <- m.scopes, s.route == w.route, do: s
    ids = MapSet.new(Enum.map(affected, & &1.scope.id))
    m = Enum.reduce(affected, m, fn s, acc -> put_scope(acc, s.scope.id, %{s | phase: :lost}) end)

    {m, rejected} =
      reject_pending(
        m,
        fn r -> r.scope != nil and MapSet.member?(ids, r.scope.id) end,
        :stale_scope
      )

    {m, active ++ rejected ++ [{:retire, w.route}]}
  end

  defp reject(m, id, code), do: {m, [{:reply, id, Outcome.failure(:rejected, code)}]}
  defp put_worker(m, w), do: %{m | workers: Map.put(m.workers, w.route.slot, w)}
  defp put_scope(m, id, s), do: %{m | scopes: Map.put(m.scopes, id, s)}
  defp drop_scope(m, id), do: %{m | scopes: Map.delete(m.scopes, id)}
  defp token(m), do: {%{m | sequence: m.sequence + 1}, Integer.to_string(m.sequence + 1)}
end
