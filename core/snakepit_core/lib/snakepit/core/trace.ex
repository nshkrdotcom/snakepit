defmodule Snakepit.Core.Trace do
  @moduledoc "Correlation carried unchanged through a request. The shell creates IDs and child spans."
  alias Snakepit.Core.{Contract, Value}
  @enforce_keys [:trace_id, :span_id]
  defstruct [:trace_id, :span_id, parent_span_id: nil, metadata: %{}]

  @type t :: %__MODULE__{
          trace_id: binary(),
          span_id: binary(),
          parent_span_id: binary() | nil,
          metadata: map()
        }

  def metadata_limits, do: [max_depth: 4, max_items: 129, max_bytes: 4096]

  def validate(%__MODULE__{} = trace) do
    if Contract.id?(trace.trace_id) and Contract.id?(trace.span_id) and
         (is_nil(trace.parent_span_id) or Contract.id?(trace.parent_span_id)) and
         valid_metadata?(trace) do
      Value.validate(trace.metadata, metadata_limits())
    else
      Contract.error(:invalid_trace, "Trace identifiers and bounded metadata are required")
    end
  end

  def validate(_), do: Contract.error(:invalid_trace, "Expected a Trace")

  defp valid_metadata?(trace) do
    is_map(trace.metadata) and not is_struct(trace.metadata) and
      map_size(trace.metadata) <= 64 and
      Enum.all?(trace.metadata, fn {key, label} ->
        is_binary(key) and
          (is_binary(label) or is_boolean(label) or
             (is_integer(label) and
                label in -9_223_372_036_854_775_808..9_223_372_036_854_775_807))
      end)
  end

  @doc "Pure propagation. The effect shell provides a fresh span ID."
  def child(%__MODULE__{} = parent, span_id),
    do: %{parent | parent_span_id: parent.span_id, span_id: span_id}

  def correlation(%{trace: %__MODULE__{} = trace, request_id: request, attempt_id: attempt}) do
    %{
      "trace_id" => trace.trace_id,
      "span_id" => trace.span_id,
      "parent_span_id" => trace.parent_span_id,
      "request_id" => request,
      "attempt_id" => attempt
    }
  end
end
