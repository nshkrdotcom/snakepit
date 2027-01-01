defmodule Snakepit.Core.Attempt do
  @moduledoc "Deterministic settlement reducer. It neither retires workers nor releases capacity."
  alias Snakepit.Core.{Outcome, Request}
  @enforce_keys [:request]
  defstruct [:request, phase: :pending, outcome: nil]

  @type t :: %__MODULE__{
          request: Request.t(),
          phase: :pending | :possibly_dispatched | :settled,
          outcome: Outcome.t() | nil
        }

  def new(%Request{} = request), do: %__MODULE__{request: request}
  def step(%__MODULE__{phase: :settled} = attempt, _event), do: {attempt, []}

  def step(%__MODULE__{phase: :pending} = attempt, :dispatch),
    do: {%{attempt | phase: :possibly_dispatched}, [:dispatch]}

  def step(%__MODULE__{phase: :pending} = attempt, {:reply, _outcome}), do: {attempt, []}

  def step(attempt, {:not_dispatched, error}),
    do: settle(attempt, Outcome.rejected(attempt.request, error))

  def step(attempt, {:reply, outcome}) do
    if Outcome.valid_for?(outcome, attempt.request),
      do: settle(attempt, outcome),
      else: fail(attempt, :invalid_reply)
  end

  def step(attempt, {:fail, error}), do: fail(attempt, error)
  def step(attempt, :deadline), do: fail(attempt, :deadline_exceeded)
  def step(attempt, :caller_down), do: fail(attempt, :caller_down)
  def step(attempt, :authority_down), do: fail(attempt, :authority_down)
  def step(attempt, _), do: {attempt, []}

  @doc "One bounded settled correlation; no result payload or cleanup authority is retained."
  def evidence(
        %Request{} = request,
        definition,
        correlation,
        %Outcome{} = delivered,
        digest \\ nil
      ) do
    %{
      request: request,
      definition: definition,
      correlation: correlation,
      delivery_status: delivered.status,
      execution_status: delivered.status,
      result_validity: delivered.result_validity,
      resource_safety: delivered.resource_safety,
      knowledge_revision: 0,
      terminal_digest: digest
    }
  end

  @doc "Refine execution knowledge only. No caller reply, publication or release follows."
  def refine(record, correlation, %Outcome{status: :completed} = terminal, digest)
      when is_map(record) and is_binary(digest) and byte_size(digest) == 32 do
    cond do
      record.correlation == nil or record.correlation !== correlation ->
        {:ignored, record}

      not Outcome.valid_for?(terminal, record.request) ->
        {:fault, :invalid_late_terminal, record}

      record.terminal_digest == digest ->
        {:duplicate, record}

      record.terminal_digest != nil ->
        {:fault, :conflicting_terminal, record}

      record.delivery_status == :completed ->
        {:known, %{record | terminal_digest: digest}}

      record.delivery_status != :unknown or record.knowledge_revision != 0 ->
        {:ignored, record}

      true ->
        assessed = Snakepit.Core.Authority.assess(record.request, record.definition, terminal)

        updated = %{
          record
          | execution_status: :completed,
            knowledge_revision: 1,
            terminal_digest: digest,
            result_validity: assessed.result_validity,
            resource_safety: :quarantine
        }

        {:refined, updated, evidence_metadata(updated)}
    end
  end

  def refine(record, _, _, _), do: {:ignored, record}

  def evidence_metadata(record) do
    correlation = record.correlation
    fence = correlation.fence

    %{
      request_id: record.request.request_id,
      attempt_id: record.request.attempt_id,
      call_id: correlation.call_id,
      delivery_seq: correlation.delivery_seq,
      session_id: fence["session_id"],
      incarnation_id: fence["incarnation_id"],
      knowledge_revision: record.knowledge_revision,
      execution_status: record.execution_status,
      result_validity: record.result_validity,
      resource_safety: record.resource_safety,
      delivery_status: record.delivery_status
    }
  end

  defp fail(%__MODULE__{phase: :pending} = attempt, reason),
    do: settle(attempt, Outcome.rejected(attempt.request, reason))

  defp fail(attempt, reason), do: settle(attempt, Outcome.unknown(attempt.request, reason))

  defp settle(attempt, outcome),
    do: {%{attempt | phase: :settled, outcome: outcome}, [{:settle, outcome}]}
end
