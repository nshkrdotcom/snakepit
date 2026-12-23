defmodule Snakepit.Core.Authority do
  @moduledoc "Pure resource checks before and after native lowering."
  alias Snakepit.Core.{Attempt, Catalog, Error, Handle, Outcome, Request, Settlement, Value}

  def validate_handles(%Handle{} = handle, scope) do
    if Handle.valid_for?(handle, scope), do: :ok, else: {:error, Error.new(:stale_handle)}
  end

  def validate_handles(%Value.Extension{value: value}, scope), do: validate_handles(value, scope)
  def validate_handles(%_{} = _value, _scope), do: :ok
  def validate_handles(value, scope) when is_list(value), do: validate_children(value, scope)

  def validate_handles(value, scope) when is_map(value),
    do: validate_children(Map.values(value), scope)

  def validate_handles(_, _), do: :ok

  defp validate_children(children, scope) do
    Enum.reduce_while(children, :ok, fn value, :ok ->
      case validate_handles(value, scope) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  def contains_handle?(%Handle{}), do: true
  def contains_handle?(%Value.Extension{value: value}), do: contains_handle?(value)
  def contains_handle?(%_{}), do: false
  def contains_handle?(value) when is_list(value), do: Enum.any?(value, &contains_handle?/1)

  def contains_handle?(value) when is_map(value),
    do: Enum.any?(Map.values(value), &contains_handle?/1)

  def contains_handle?(_), do: false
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

  def prepare(catalog, request, inventory) do
    with :ok <- operand_for(Request.input(request.operation), request.scope, inventory),
         {:ok, prepared} <- Catalog.prepare(catalog, request),
         :ok <- operand_for(prepared.operation.payload, request.scope, inventory),
         :ok <- room(prepared.definition, inventory) do
      {:ok, prepared}
    end
  end

  defp operand_for(value, scope, :attached), do: validate_handles(value, scope)
  defp operand_for(value, scope, inventory), do: operand(value, scope, inventory)

  defp room(_, :attached), do: :ok

  defp room(%{result: :handle}, handles) when map_size(handles) >= 32,
    do: {:error, Error.new(:handle_capacity)}

  defp room(%{result: result}, _) when result in [:copy, :handle], do: :ok
  defp room(_, _), do: {:error, Error.new(:unknown_resource_bound)}

  def grant(now, deadline, _) when deadline <= now, do: {:error, Error.new(:deadline_exceeded)}
  def grant(_, _, nil), do: :ok

  def grant(now, deadline, lease) do
    needed = deadline + lease.reserve

    cond do
      needed < lease.until -> :ok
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
