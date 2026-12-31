defmodule Snakepit.Core.Outcome do
  @moduledoc "Observed invocation result, independent of worker eligibility and physical reclamation."
  alias Snakepit.Core.{Authority, Contract, Error, Request, Trace, Value}
  @enforce_keys [:status, :request_id, :attempt_id, :trace]
  defstruct [
    :status,
    :request_id,
    :attempt_id,
    :trace,
    value: nil,
    error: nil,
    worker: nil,
    result_validity: :unchecked,
    resource_safety: :unassessed
  ]

  @type worker :: %{worker_id: binary(), incarnation_id: binary()}
  @type t :: %__MODULE__{
          status: :rejected | :completed | :unknown,
          request_id: binary(),
          attempt_id: binary(),
          trace: Trace.t(),
          value: Value.t(),
          error: Error.t() | nil,
          result_validity: :unchecked | :valid | :invalid,
          resource_safety: :unassessed | :quarantine,
          worker: worker() | nil
        }

  def completed(request, value), do: build(request, :completed, value, nil)
  def failed(request, %Error{} = error), do: build(request, :completed, nil, error)

  def rejected(request, reason, details \\ %{}),
    do: build(request, :rejected, nil, error(reason, details))

  def unknown(request, reason, details \\ %{}),
    do: build(request, :unknown, nil, error(reason, details))

  def valid_for?(%__MODULE__{} = outcome, %Request{} = request) do
    validate(outcome) == :ok and
      outcome.request_id == request.request_id and outcome.attempt_id == request.attempt_id and
      outcome.trace == request.trace
  end

  def valid_for?(_, _), do: false

  def validate(%__MODULE__{} = outcome) do
    valid_shape =
      case {outcome.status, outcome.error} do
        {:completed, nil} ->
          true

        {status, %Error{code: code, message: message, details: details}}
        when status in [:rejected, :completed, :unknown] ->
          bounded_error?(code, message, details) and is_nil(outcome.value)

        _ ->
          false
      end

    if valid_shape and valid_assessment?(outcome) and
         Contract.fields(outcome, [:request_id, :attempt_id]) do
      with :ok <- Trace.validate(outcome.trace),
           :ok <- Value.validate(outcome.value),
           do: validate_worker(outcome.worker)
    else
      Contract.error(:invalid_outcome, "Outcome shape, identity or bounded error is invalid")
    end
  end

  def validate(_), do: Contract.error(:invalid_outcome, "Expected an Outcome")

  defp bounded_error?(code, message, details) do
    ((is_atom(code) and not is_nil(code)) or Contract.id?(code)) and is_binary(message) and
      byte_size(message) <= 4096 and String.valid?(message) and
      valid_details?(details)
  end

  defp valid_details?(details) do
    is_map(details) and not is_struct(details) and
      not Authority.contains_handle?(details) and
      Value.validate(details, max_depth: 8, max_items: 256, max_bytes: 16_384) == :ok
  end

  defp valid_assessment?(%{
         result_validity: :invalid,
         status: :completed,
         error: %Error{code: code},
         resource_safety: :quarantine
       }),
       do: code in [:invalid_foreign_result, :missing_assessment]

  defp valid_assessment?(%{
         result_validity: :valid,
         status: :completed,
         error: nil,
         resource_safety: safety
       }),
       do: safety in [:unassessed, :quarantine]

  defp valid_assessment?(%{result_validity: :unchecked, resource_safety: s}),
    do: s in [:unassessed, :quarantine]

  defp valid_assessment?(_), do: false

  defp validate_worker(nil), do: :ok

  defp validate_worker(%{worker_id: worker, incarnation_id: incarnation} = identity)
       when map_size(identity) == 2 do
    if Contract.id?(worker) and Contract.id?(incarnation),
      do: :ok,
      else: Contract.error(:invalid_outcome, "Outcome worker identity must be portable")
  end

  defp validate_worker(_),
    do: Contract.error(:invalid_outcome, "Outcome worker identity must be portable")

  defp error(%Error{} = error, _), do: error
  defp error(code, details), do: Error.new(code, "", details)

  defp build(request, status, value, error) do
    %__MODULE__{
      status: status,
      resource_safety: if(status == :unknown, do: :quarantine, else: :unassessed),
      request_id: request.request_id,
      attempt_id: request.attempt_id,
      trace: request.trace,
      value: value,
      error: error
    }
  end
end
