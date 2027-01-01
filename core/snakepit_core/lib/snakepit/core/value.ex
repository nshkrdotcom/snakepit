defmodule Snakepit.Core.Value.Bytes do
  @moduledoc "Explicit opaque bytes, distinct from UTF-8 strings."
  @enforce_keys [:data]
  defstruct [:data]
  @type t :: %__MODULE__{data: binary()}
end

defmodule Snakepit.Core.Value.Extension do
  @moduledoc "Namespaced guest semantics around a recursively portable value."
  @enforce_keys [:namespace, :name, :value]
  defstruct [:namespace, :name, :value]
  @type t :: %__MODULE__{namespace: binary(), name: binary(), value: Snakepit.Core.Value.t()}
end

defmodule Snakepit.Core.Value do
  @moduledoc "Bounded copied control-plane values and portable inert references; user maps are always data. Native-local resource tokens and bulk transfer are separate profiles."
  alias Snakepit.Core.{Contract, Error, Handle}
  alias __MODULE__.{Bytes, Extension}

  @type t ::
          nil
          | boolean()
          | integer()
          | float()
          | binary()
          | [t()]
          | %{optional(binary()) => t()}
          | Bytes.t()
          | Extension.t()
          | Handle.t()
  @integer_limit Integer.pow(10, 4096)
  @defaults [max_depth: 32, max_items: 10_000, max_bytes: 1_048_576]

  def validate(value, opts \\ []) do
    case walk(value, 0, {0, 0}, bounds(opts)) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @doc "Meter semantic roots together. Names and top-level resource operands are control data."
  @max_slot_handles 64
  def validate_slots(slots)
      when is_map(slots) and not is_struct(slots) and map_size(slots) <= 64 do
    limits = Map.put(bounds([]), :slots, true)

    Enum.reduce_while(slots, {:ok, {0, 0, 0}}, fn {key, value}, {:ok, state} ->
      with true <-
             is_binary(key) and byte_size(key) in 1..64 and
               Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, key),
           {:ok, next} <- root(value, state, limits) do
        {:cont, {:ok, next}}
      else
        false -> {:halt, invalid("Invalid argument name")}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      error -> error
    end
  end

  def validate_slots(_), do: invalid("Expected up to 64 named slots")

  defp root(%Handle{} = h, {items, bytes, handles}, _) when handles < @max_slot_handles do
    with :ok <- Handle.validate(h), do: {:ok, {items, bytes, handles + 1}}
  end

  defp root(%Handle{}, _, _), do: invalid("Slot handle count exceeds limit")

  defp root(value, state, limits), do: walk(value, 0, state, limits)

  def encode(value, opts \\ []) do
    with :ok <- validate(value, opts), do: {:ok, to_wire(value, &Base.encode64/1)}
  end

  def decode(wire, opts \\ []) do
    limits = bounds(opts)

    with {:ok, value, _} <- from_wire(wire, 0, {0, 0}, limits), do: {:ok, value}
  end

  defp bounds(opts), do: Map.new(Keyword.merge(@defaults, opts))
  defp invalid(message), do: {:error, Error.new(:invalid_value, message)}

  defp charge(depth, {items, bytes, handles}, extra, limits) do
    with {:ok, {next_items, next_bytes}} <- charge(depth, {items, bytes}, extra, limits),
         do: {:ok, {next_items, next_bytes, handles}}
  end

  defp charge(depth, {items, bytes}, extra, limits) do
    cond do
      depth > limits.max_depth -> invalid("Value exceeds nesting depth")
      items + 1 > limits.max_items -> invalid("Value exceeds node count")
      bytes + extra > limits.max_bytes -> invalid("Value exceeds byte budget")
      true -> {:ok, {items + 1, bytes + extra}}
    end
  end

  defp walk(nil, depth, state, limits), do: charge(depth, state, 0, limits)

  defp walk(value, depth, state, limits) when is_boolean(value),
    do: charge(depth, state, 1, limits)

  defp walk(value, depth, state, limits)
       when is_integer(value) and value in -9_223_372_036_854_775_808..9_223_372_036_854_775_807,
       do: charge(depth, state, 8, limits)

  defp walk(value, depth, state, %{slots: true} = limits)
       when is_integer(value) and value in 0..18_446_744_073_709_551_615,
       do: charge(depth, state, 8, limits)

  defp walk(%Handle{} = handle, depth, {items, bytes, handles}, %{slots: true} = limits)
       when handles < @max_slot_handles do
    with :ok <- Handle.validate(handle),
         do: walk(Handle.to_map(handle), depth, {items, bytes, handles + 1}, limits)
  end

  defp walk(%Handle{}, _, _, %{slots: true}), do: invalid("Slot handle count exceeds limit")

  defp walk(value, _, _, %{slots: true}) when is_integer(value),
    do: invalid("Integer outside i64/u64 range")

  defp walk(value, depth, state, limits) when is_integer(value) do
    # Bound the work before conversion; sign is part of the 4096 byte limit.
    if abs(value) < @integer_limit do
      digits = byte_size(Integer.to_string(value))

      if digits <= 4096,
        do: charge(depth, state, digits, limits),
        else: invalid("Integer exceeds decimal limit")
    else
      invalid("Integer exceeds decimal limit")
    end
  end

  defp walk(value, depth, state, limits) when is_float(value) do
    if finite?(value),
      do: charge(depth, state, 8, limits),
      else: invalid("Only finite floats are portable")
  end

  defp walk(value, depth, state, limits) when is_binary(value) do
    if String.valid?(value),
      do: charge(depth, state, byte_size(value), limits),
      else: invalid("Use Value.Bytes for non-UTF-8 data")
  end

  defp walk(%Bytes{data: data}, depth, state, limits) when is_binary(data),
    do: charge(depth, state, byte_size(data), limits)

  defp walk(%Extension{} = extension, depth, state, limits) do
    if Contract.id?(extension.namespace) and Contract.id?(extension.name) do
      with {:ok, next} <-
             charge(
               depth,
               state,
               byte_size(extension.namespace) + byte_size(extension.name),
               limits
             ),
           do: walk(extension.value, depth + 1, next, limits)
    else
      invalid("Extension needs bounded namespace and name")
    end
  end

  defp walk(%Handle{} = handle, depth, state, limits) do
    with :ok <- Handle.validate(handle), do: walk(Handle.to_map(handle), depth, state, limits)
  end

  defp walk(%_{} = _value, _depth, _state, _limits),
    do: invalid("Arbitrary structs are not portable values")

  defp walk(value, depth, state, limits) when is_list(value) do
    with {:ok, next} <- charge(depth, state, 0, limits) do
      walk_list(value, depth + 1, next, limits)
    end
  end

  defp walk(value, depth, state, limits) when is_map(value) do
    with {:ok, next} <- charge(depth, state, 0, limits) do
      walk_map(value, depth, next, limits)
    end
  end

  defp walk(_, _, _, _), do: invalid("Value contains a nonportable term")

  defp walk_field(key, item, depth, current, limits) do
    if is_binary(key) and String.valid?(key) do
      with {:ok, after_key} <- charge(depth + 1, current, byte_size(key), limits),
           do: walk(item, depth + 1, after_key, limits)
    else
      invalid("Neutral map keys must be UTF-8 strings")
    end
  end

  defp walk_map(value, depth, next, limits) do
    Enum.reduce_while(value, {:ok, next}, fn {key, item}, {:ok, current} ->
      result =
        walk_field(key, item, depth, current, limits)

      case result do
        {:ok, updated} -> {:cont, {:ok, updated}}
        error -> {:halt, error}
      end
    end)
  end

  defp walk_list([], _depth, state, _limits), do: {:ok, state}

  defp walk_list([head | tail], depth, state, limits) do
    with {:ok, next} <- walk(head, depth, state, limits), do: walk_list(tail, depth, next, limits)
  end

  defp walk_list(_, _, _, _), do: invalid("Improper lists are not portable values")

  defp finite?(value) do
    <<_::1, exponent::11, _::52>> = <<value::float-64>>
    exponent != 2047
  end

  @doc "Project an already validated guest root with raw byte slices."
  def guest_root(value), do: to_wire(value, &Function.identity/1)

  @doc "Decode raw guest bytes without creating a Base64 tree."
  def decode_guest(wire), do: decode(wire, raw_bytes: true)

  defp to_wire(nil, _), do: %{"type" => "null"}
  defp to_wire(value, _) when is_boolean(value), do: %{"type" => "boolean", "value" => value}

  defp to_wire(value, _) when is_integer(value),
    do: %{"type" => "integer", "value" => Integer.to_string(value)}

  defp to_wire(value, _) when is_float(value), do: %{"type" => "float", "value" => value}
  defp to_wire(value, _) when is_binary(value), do: %{"type" => "string", "value" => value}
  defp to_wire(%Bytes{data: data}, bytes), do: %{"type" => "bytes", "value" => bytes.(data)}

  defp to_wire(%Extension{} = value, bytes),
    do: %{
      "type" => "extension",
      "namespace" => value.namespace,
      "name" => value.name,
      "value" => to_wire(value.value, bytes)
    }

  defp to_wire(%Handle{} = handle, _), do: %{"type" => "handle", "value" => Handle.to_map(handle)}

  defp to_wire(value, bytes) when is_list(value),
    do: %{"type" => "list", "value" => Enum.map(value, &to_wire(&1, bytes))}

  defp to_wire(value, bytes) when is_map(value),
    do: %{
      "type" => "map",
      "value" =>
        value
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map(fn {key, item} -> [key, to_wire(item, bytes)] end)
    }

  defp from_wire(%{"type" => "null"} = wire, depth, state, limits) when map_size(wire) == 1,
    do: decoded(nil, depth, state, limits)

  defp from_wire(%{"type" => "boolean", "value" => value} = wire, depth, state, limits)
       when map_size(wire) == 2 and is_boolean(value),
       do: decoded(value, depth, state, limits)

  defp from_wire(%{"type" => "string", "value" => value} = wire, depth, state, limits)
       when map_size(wire) == 2 and is_binary(value),
       do: decoded(value, depth, state, limits)

  defp from_wire(%{"type" => "float", "value" => value} = wire, depth, state, limits)
       when map_size(wire) == 2 and is_float(value),
       do: decoded(value, depth, state, limits)

  defp from_wire(%{"type" => "integer", "value" => value} = wire, depth, state, limits)
       when map_size(wire) == 2 and is_binary(value) do
    if byte_size(value) <= 4096 and value != "-0" and
         Regex.match?(~r/\A-?(0|[1-9][0-9]*)\z/, value),
       do: decoded(String.to_integer(value), depth, state, limits),
       else: invalid("Integer must be a canonical decimal string")
  end

  defp from_wire(
         %{"type" => "bytes", "value" => data} = wire,
         depth,
         state,
         %{raw_bytes: true} = limits
       )
       when map_size(wire) == 2 and is_binary(data),
       do: decoded(%Bytes{data: data}, depth, state, limits)

  defp from_wire(%{"type" => "bytes", "value" => value} = wire, depth, state, limits)
       when map_size(wire) == 2 and is_binary(value) do
    # Base64 adds at most one third plus padding; reject before allocating decoded bytes.
    if byte_size(value) <= div(limits.max_bytes * 4, 3) + 4 do
      decode_bytes(value, depth, state, limits)
    else
      invalid("Encoded bytes exceed budget")
    end
  end

  defp from_wire(%{"type" => "handle", "value" => map} = wire, depth, state, limits)
       when map_size(wire) == 2 do
    with {:ok, handle} <- Handle.from_map(map), do: decoded(handle, depth, state, limits)
  end

  defp from_wire(
         %{"type" => "extension", "namespace" => namespace, "name" => name, "value" => child} =
           wire,
         depth,
         state,
         limits
       )
       when map_size(wire) == 4 do
    if Contract.id?(namespace) and Contract.id?(name) do
      with {:ok, next} <- charge(depth, state, byte_size(namespace) + byte_size(name), limits),
           {:ok, value, after_child} <- from_wire(child, depth + 1, next, limits),
           do: {:ok, %Extension{namespace: namespace, name: name, value: value}, after_child}
    else
      invalid("Extension name is invalid")
    end
  end

  defp from_wire(%{"type" => "list", "value" => values} = wire, depth, state, limits)
       when map_size(wire) == 2 and is_list(values) do
    with {:ok, next} <- charge(depth, state, 0, limits) do
      decode_list(values, next, depth, limits)
    end
  end

  defp from_wire(%{"type" => "map", "value" => pairs} = wire, depth, state, limits)
       when map_size(wire) == 2 and is_list(pairs) do
    with {:ok, next} <- charge(depth, state, 0, limits) do
      decode_map(pairs, next, depth, limits)
    end
  end

  defp from_wire(_, _, _, _), do: invalid("Unknown or malformed wire value")

  defp decode_bytes(value, depth, state, limits) do
    case Base.decode64(value) do
      {:ok, bytes} ->
        if Base.encode64(bytes) == value,
          do: decoded(%Bytes{data: bytes}, depth, state, limits),
          else: invalid("Noncanonical base64")

      :error ->
        invalid("Bytes must be valid base64")
    end
  end

  defp decode_list(values, next, depth, limits) do
    Enum.reduce_while(values, {:ok, [], next}, fn wire, {:ok, result, current} ->
      case from_wire(wire, depth + 1, current, limits) do
        {:ok, value, updated} -> {:cont, {:ok, [value | result], updated}}
        error -> {:halt, error}
      end
    end)
    |> reverse_list()
  end

  defp decode_map(pairs, next, depth, limits) do
    Enum.reduce_while(pairs, {:ok, %{}, next}, fn
      [key, wire], {:ok, result, current} when is_binary(key) ->
        if Map.has_key?(result, key) or not String.valid?(key) do
          {:halt, invalid("Duplicate or invalid map key")}
        else
          decode_pair(key, wire, depth, current, limits, result)
        end

      _, _ ->
        {:halt, invalid("Map must contain string-key/value pairs")}
    end)
  end

  defp decode_pair(key, wire, depth, current, limits, result) do
    with {:ok, after_key} <- charge(depth + 1, current, byte_size(key), limits),
         {:ok, value, updated} <- from_wire(wire, depth + 1, after_key, limits) do
      {:cont, {:ok, Map.put(result, key, value), updated}}
    else
      error -> {:halt, error}
    end
  end

  defp decoded(value, depth, state, limits) do
    with {:ok, updated} <- walk(value, depth, state, limits), do: {:ok, value, updated}
  end

  defp reverse_list({:ok, values, state}), do: {:ok, Enum.reverse(values), state}
  defp reverse_list(error), do: error
end
