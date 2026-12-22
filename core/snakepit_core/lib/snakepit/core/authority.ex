defmodule Snakepit.Core.Authority do
  @moduledoc "Pure resource checks before and after native lowering."
  alias Snakepit.Core.{Error, Handle, Value}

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
end
