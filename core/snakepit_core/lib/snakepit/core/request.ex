defmodule Snakepit.Core.Request do
  @moduledoc "One invocation attempt. Budget is a remaining duration, never an absolute clock reading."
  alias Snakepit.Core.{Contract, Invocation, Operation, Requirements, Scope, Trace}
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
          operation: Invocation.t() | Operation.t(),
          budget_ms: pos_integer(),
          trace: Trace.t(),
          scope: Scope.t() | nil,
          requirements: Requirements.t() | nil
        }

  @default_budget_ms 5_000
  @maximum_budget_ms 86_400_000
  def default_budget_ms, do: @default_budget_ms
  def maximum_budget_ms, do: @maximum_budget_ms

  def resource(name, scope, payload, opts) do
    %__MODULE__{
      request_id: Keyword.fetch!(opts, :request_id),
      attempt_id: Keyword.fetch!(opts, :attempt_id),
      trace: Keyword.fetch!(opts, :trace),
      budget_ms: Keyword.get(opts, :budget_ms, @default_budget_ms),
      scope: scope,
      requirements: if(name == "open_scope", do: Keyword.get(opts, :requirements), else: nil),
      operation: %Operation{namespace: "snakepit.resource", name: name, payload: payload}
    }
  end

  def input(%Invocation{input: input}), do: input
  def input(%Operation{payload: payload}), do: payload
  def route(%Invocation{ref: ref}), do: {:contract, ref}
  def route(%Operation{namespace: namespace}), do: namespace

  @doc "Identity bound to a single local reservation. Excludes user input and remaining budget."
  def checkout_key(%__MODULE__{} = r) do
    operation =
      case r.operation do
        %Invocation{ref: ref} -> {:contract, ref}
        %Operation{namespace: ns, name: name} -> {ns, name}
      end

    {r.request_id, r.attempt_id, r.scope, operation, r.requirements}
  end

  # A referenced native dispatch is legal only between the authority and Binding.
  def ingress(%__MODULE__{operation: %Operation{ref: ref}}) when not is_nil(ref),
    do: Contract.error(:unapproved_dispatch, "Expected semantic input")

  def ingress(request), do: validate(request)

  defp validate_operation(%Invocation{} = invocation), do: Invocation.validate(invocation)
  defp validate_operation(operation), do: Operation.validate(operation)

  def validate(%__MODULE__{} = request) do
    if Contract.fields(request, [:request_id, :attempt_id]) and
         is_integer(request.budget_ms) and request.budget_ms in 1..@maximum_budget_ms do
      with :ok <- validate_operation(request.operation),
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
