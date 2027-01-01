defmodule Snakepit.Core.Authority do
  @moduledoc "Pure resource checks before and after native lowering."
  alias Snakepit.Core.{Attempt, Catalog, Error, Handle, Outcome, Request, Settlement, Value}

  def validate_handles(value, scope) do
    if invalid_handle?(value, scope), do: {:error, Error.new(:stale_handle)}, else: :ok
  end

  # Without a scope every handle is invalid, including nested extension values.
  def contains_handle?(value), do: invalid_handle?(value, nil)

  defp invalid_handle?(%Handle{} = h, scope), do: not Handle.valid_for?(h, scope)
  defp invalid_handle?(%Value.Extension{value: v}, scope), do: invalid_handle?(v, scope)
  defp invalid_handle?(%_{}, _), do: false
  defp invalid_handle?(v, scope) when is_list(v), do: Enum.any?(v, &invalid_handle?(&1, scope))

  defp invalid_handle?(v, scope) when is_map(v),
    do: Enum.any?(v, fn {_, child} -> invalid_handle?(child, scope) end)

  defp invalid_handle?(_, _), do: false

  # The copied serial profile supports only a direct, single handle operand.
  def operand(%Handle{} = h, scope, handles) do
    with :ok <- validate_handles(h, scope), true <- Map.get(handles, h.id) == h do
      :ok
    else
      _ -> {:error, Error.new(:stale_handle)}
    end
  end

  def operand(value, _, _) do
    if contains_handle?(value), do: {:error, Error.new(:unsupported_handle_shape)}, else: :ok
  end

  def prepare(catalog, request, inventory, handle_limit \\ 32) do
    with :ok <- check_input(request.operation, request.scope, inventory),
         {:ok, prepared} <- Catalog.prepare(catalog, request),
         :ok <- check_lowered(prepared, request.scope, inventory),
         {:ok, ids} <- consumed_ids(prepared.operation, prepared.definition),
         :ok <- room(prepared.definition, inventory, ids, handle_limit) do
      {:ok, prepared}
    end
  end

  defp check_input(%Snakepit.Core.Invocation{input: slots}, scope, inventory) when is_map(slots),
    do: check_slots(slots, scope, inventory)

  defp check_input(op, scope, inventory), do: check_nested(Request.input(op), scope, inventory)

  # Invocation and lowered Operation both meter slots before use, permitting
  # bounded fenced handles (top-level or nested inside structured values). Every
  # handle must match the active scope and live inventory before dispatch.
  defp check_slots(slots, scope, inventory) when not is_struct(slots) and map_size(slots) <= 64 do
    Enum.reduce_while(slots, :ok, fn {_, value}, :ok ->
      case check_slot_value(value, scope, inventory) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp check_slots(_, _, _), do: {:error, Error.new(:invalid_value)}

  defp check_slot_value(%Handle{} = handle, scope, inventory),
    do: operand_for(handle, scope, inventory)

  defp check_slot_value(%Value.Extension{value: value}, scope, inventory),
    do: check_slot_value(value, scope, inventory)

  defp check_slot_value(%_{}, _, _), do: :ok

  defp check_slot_value(list, scope, inventory) when is_list(list) do
    Enum.reduce_while(list, :ok, fn item, :ok ->
      case check_slot_value(item, scope, inventory) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp check_slot_value(map, scope, inventory) when is_map(map) do
    Enum.reduce_while(map, :ok, fn {_, item}, :ok ->
      case check_slot_value(item, scope, inventory) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp check_slot_value(_, _, _), do: :ok

  # Catalog returns the original direct operation unchanged. Only a lowering
  # can introduce a second operand at this boundary.
  defp check_lowered(%{definition: nil}, _, _), do: :ok

  defp check_lowered(
         %{operation: %{payload: %Snakepit.Core.Operation.Slots{values: slots}}},
         scope,
         inventory
       ),
       do: check_slots(slots, scope, inventory)

  defp check_lowered(prepared, scope, inventory),
    do: check_nested(prepared.operation.payload, scope, inventory)

  # Nested handles remain inert data until the selected host policy admits the
  # operation. Validate cumulative portable bounds and each exact owned handle;
  # the neutral authority has no language-specific namespace exception.
  defp check_nested(value, scope, inventory) do
    with :ok <- Value.validate(value), do: check_slot_value(value, scope, inventory)
  end

  defp operand_for(value, scope, :attached), do: validate_handles(value, scope)
  defp operand_for(value, scope, inventory), do: operand(value, scope, inventory)

  def consumed_ids(_, %{consumes: [], mutates: []}), do: {:ok, []}
  def consumed_ids(_, nil), do: {:ok, []}

  def consumed_ids(%{payload: %Snakepit.Core.Operation.Slots{values: slots}}, defn) do
    exclusive = defn.consumes ++ defn.mutates
    counts = Enum.frequencies(handle_ids(slots))

    if Enum.all?(exclusive, fn name ->
         case slots[name] do
           %Handle{id: id} -> counts[id] == 1
           _ -> false
         end
       end) do
      {:ok, Enum.map(defn.consumes, &slots[&1].id)}
    else
      {:error, Error.new(:invalid_arguments)}
    end
  end

  def consumed_ids(_, _), do: {:error, Error.new(:invalid_arguments)}

  defp handle_ids(%Handle{id: id}), do: [id]
  defp handle_ids(%Value.Extension{value: value}), do: handle_ids(value)
  defp handle_ids(%_{}), do: []
  defp handle_ids(v) when is_list(v), do: Enum.flat_map(v, &handle_ids/1)
  defp handle_ids(v) when is_map(v), do: Enum.flat_map(v, fn {_, child} -> handle_ids(child) end)
  defp handle_ids(_), do: []

  defp room(_, :attached, _, _), do: :ok

  defp room(%{result: :handle}, handles, ids, limit)
       when map_size(handles) - length(ids) >= limit,
       do: {:error, Error.new(:handle_capacity)}

  defp room(%{result: result}, _, _, _) when result in [:copy, :handle, :dynamic], do: :ok
  defp room(nil, _, _, _), do: :ok
  defp room(_, _, _, _), do: {:error, Error.new(:unknown_resource_bound)}

  @doc "Bounded live-reference projection after the approved result assessment."
  def returned_handles(value), do: collect_handles(value, [])
  defp collect_handles(%Handle{} = handle, acc), do: [handle | acc]
  defp collect_handles(%Value.Extension{value: value}, acc), do: collect_handles(value, acc)
  defp collect_handles(%_{}, acc), do: acc

  defp collect_handles(value, acc) when is_list(value),
    do: Enum.reduce(value, acc, &collect_handles/2)

  defp collect_handles(value, acc) when is_map(value),
    do: Enum.reduce(value, acc, fn {_, child}, a -> collect_handles(child, a) end)

  defp collect_handles(_, acc), do: acc

  def grant(now, deadline, _) when deadline <= now, do: {:error, Error.new(:deadline_exceeded)}
  def grant(_, _, nil), do: :ok

  def grant(now, deadline, lease) do
    needed = deadline + lease.reserve

    cond do
      needed < min(lease.until, lease.hard) -> :ok
      needed < min(lease.hard, now + lease.ttl) -> :refresh
      true -> {:error, Error.new(:insufficient_lease)}
    end
  end

  def dispatch(request) do
    {attempt, [:dispatch]} = Attempt.step(Attempt.new(request), :dispatch)
    attempt
  end

  def assess(request, definition, raw) do
    receipt = %{raw | result_validity: :unchecked, resource_safety: :unassessed}

    if Outcome.valid_for?(receipt, request),
      do: Settlement.assess(receipt, definition),
      else: {:error, :possibly_dispatched, Error.new(:invalid_reply)}
  end

  # Correlate the terminal while the member still owns the lane. A late
  # terminal never grants publication, even if the timer message is queued.
  def resolve(attempt, event, identity, now, deadline) do
    event = if now >= deadline and match?({:reply, _}, event), do: :deadline, else: event
    {settled, _} = Attempt.step(attempt, event)
    worker = Map.take(identity, [:worker_id, :incarnation_id])
    outcome = %{settled.outcome | worker: worker}

    if validate_handles(outcome.value, attempt.request.scope) == :ok,
      do: outcome,
      else: %{Outcome.unknown(attempt.request, :invalid_reply) | worker: worker}
  end

  def publication?(action, %Outcome{status: :completed, error: nil, value: v}),
    do: action == :open_scope or match?({:open_scope, _}, action) or contains_handle?(v)

  def publication?(_, _), do: false

  def confirm?(now, deadline, connected, alive), do: now < deadline and connected and alive
end
