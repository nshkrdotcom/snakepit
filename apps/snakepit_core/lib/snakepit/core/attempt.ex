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

  defp fail(%__MODULE__{phase: :pending} = attempt, reason),
    do: settle(attempt, Outcome.rejected(attempt.request, reason))

  defp fail(attempt, reason), do: settle(attempt, Outcome.unknown(attempt.request, reason))

  defp settle(attempt, outcome),
    do: {%{attempt | phase: :settled, outcome: outcome}, [{:settle, outcome}]}
end
