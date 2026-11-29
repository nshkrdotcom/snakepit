defmodule Snakepit.Core.Request do
  @moduledoc "One invocation attempt. Budget is a remaining duration, never an absolute clock reading."
  alias Snakepit.Core.{Contract, Operation, Requirements, Scope, Trace}
  @enforce_keys [:request_id, :attempt_id, :operation, :budget_ms, :trace]
  defstruct [
    :request_id,
    :attempt_id,
    :operation,
    :budget_ms,
    :trace,
    scope: nil,
    requirements: nil
  ]

  @type t :: %__MODULE__{
          request_id: binary(),
          attempt_id: binary(),
          operation: Operation.t(),
          budget_ms: pos_integer(),
          trace: Trace.t(),
          scope: Scope.t() | nil,
          requirements: Requirements.t() | nil
        }

  def validate(%__MODULE__{} = request) do
    if Contract.fields(request, [:request_id, :attempt_id]) and
         is_integer(request.budget_ms) and request.budget_ms > 0 do
      with :ok <- Operation.validate(request.operation),
           :ok <- Trace.validate(request.trace),
           :ok <- validate_scope(request.scope),
           :ok <- Requirements.validate(request.requirements),
           do: :ok
    else
      Contract.error(:invalid_request, "Request needs identity and a positive remaining budget")
    end
  end

  def validate(_), do: Contract.error(:invalid_request, "Expected a Request")
  defp validate_scope(nil), do: :ok
  defp validate_scope(scope), do: Scope.validate(scope)
end
