defmodule Snakepit.Core.Settlement do
  @moduledoc "Authority assessment precedes publication. Consumers can only correlate its decision."
  alias Snakepit.Core.{Authority, Definition, Error, Invocation, Outcome}

  def resolve(request, {:ok, reply}) do
    cond do
      not Outcome.valid_for?(reply, request) ->
        resolve(request, {:error, :invalid_settlement})

      match?(%Invocation{}, request.operation) and reply.status == :completed and
        reply.error == nil and reply.result_validity != :valid ->
        # The authority broke its protocol. Never publish an unchecked value or
        # infer nondispatch. Only that authority can quarantine its physical owner.
        invalid(reply, :missing_assessment)

      true ->
        reply
    end
  end

  def resolve(request, {:error, reason}),
    do: %{Outcome.unknown(request, reason) | resource_safety: :quarantine}

  def assess(%Outcome{status: :completed, error: nil} = receipt, %Definition{} = definition) do
    shape =
      case definition.result do
        :copy -> not Authority.contains_handle?(receipt.value)
        :handle -> is_struct(receipt.value, Snakepit.Core.Handle)
        :dynamic -> true
      end

    case shape && definition.adapter.validate_result(definition, receipt.value) do
      :ok -> %{receipt | result_validity: :valid}
      _ -> invalid(receipt, :invalid_foreign_result)
    end
  rescue
    _ -> invalid(receipt, :invalid_foreign_result)
  catch
    _, _ -> invalid(receipt, :invalid_foreign_result)
  end

  def assess(
        %Outcome{status: :completed, error: %Error{code: :invalid_foreign_result}} = receipt,
        _
      ),
      do: %{receipt | result_validity: :invalid, resource_safety: :quarantine}

  def assess(
        %Outcome{status: :completed, error: %Error{code: "cleanup_unresolved"}} = receipt,
        _
      ),
      do: %{receipt | resource_safety: :quarantine}

  def assess(%Outcome{status: :unknown} = receipt, _),
    do: %{receipt | resource_safety: :quarantine}

  def assess(receipt, _), do: receipt

  defp invalid(reply, code),
    do: %{
      reply
      | value: nil,
        error: Error.new(code),
        result_validity: :invalid,
        resource_safety: :quarantine
    }
end
