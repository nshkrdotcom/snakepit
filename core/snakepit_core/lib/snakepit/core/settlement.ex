defmodule Snakepit.Core.Settlement do
  @moduledoc """
  Single result decision for worker and invoke-only executors. A trusted,
  deterministic checker supplies evidence only. Never accepts a replacement
  value, retries, changes certainty or releases a physical slot.
  """
  alias Snakepit.Core.{Error, Outcome}

  # The execution shell captures failures. This pure decision is also used by
  # clients with no worker, so language runtimes never classify a receipt.
  def resolve(request, captured, check \\ nil)
  def resolve(request, {:ok, reply}, check) do
    if Outcome.valid_for?(reply, request),
      do: assess(reply, check),
      else: resolve(request, {:error, :invalid_settlement}, nil)
  end
  def resolve(request, {:error, reason}, _),
    do: assess(Outcome.unknown(request, reason), nil)

  # Called before a completed result is published. Only an executor local
  # to this host can return a previously assessed result.
  def assess(%Outcome{status: :completed, error: nil, result_validity: :unchecked} = reply, check)
      when is_function(check, 1) do
    case verdict(check, reply.value) do
      :ok -> %{reply | result_validity: :valid}
      _ -> %{reply | value: nil, error: Error.new(:invalid_foreign_result),
             result_validity: :invalid, resource_safety: :quarantine}
    end
  end
  def assess(%Outcome{status: :unknown} = reply, _), do: %{reply | resource_safety: :quarantine}
  def assess(reply, _), do: reply

  defp verdict(check, value) do
    check.(value)
  rescue
    _ -> :invalid
  catch
    _, _ -> :invalid
  end
end
