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

  def validate(%__MODULE__{} = trace) do
    if Contract.id?(trace.trace_id) and Contract.id?(trace.span_id) and
         (is_nil(trace.parent_span_id) or Contract.id?(trace.parent_span_id)) and
         is_map(trace.metadata) do
      Value.validate(trace.metadata, max_depth: 4, max_items: 64, max_bytes: 4096)
    else
      Contract.error(:invalid_trace, "Trace identifiers and bounded metadata are required")
    end
  end

  def validate(_), do: Contract.error(:invalid_trace, "Expected a Trace")
end
