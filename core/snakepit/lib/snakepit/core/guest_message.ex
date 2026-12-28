defmodule Snakepit.Core.GuestMessage do
  @moduledoc "Linked serial guest message projections."
  alias Snakepit.Core.{Authority, Error, Outcome, Scope, Value}

  def value(value) do
    :ok = Value.validate(value)
    Value.guest_root(value)
  end

  @doc "Validate a guest value using the neutral semantic budgets."
  def unwrap(value) do
    case Value.decode_guest(value) do
      {:ok, decoded} -> {:ok, decoded}
      _ -> :error
    end
  rescue
    _ in [ArgumentError, FunctionClauseError, MatchError, ErlangError] -> :error
  end

  def request(method, id, body),
    do: %{
      "protocol" => 2,
      "kind" => "request",
      "method" => method,
      "call_id" => id,
      "body" => body
    }

  defp payload(%Snakepit.Core.Operation.Slots{values: slots}) do
    # Only Catalog.prepare can supply Slots here. Operation.validate checked
    # this immutable payload after lowering, including the shared budget.
    %{
      "type" => "slots",
      "value" => for({key, item} <- Enum.sort(slots), do: [key, Value.guest_root(item)])
    }
  end

  defp payload(value), do: value(value)

  def invocation(r, op, budget) do
    %{
      "request_id" => r.request_id,
      "attempt_id" => r.attempt_id,
      "budget_ms" => budget,
      "scope" => if(r.scope, do: Scope.to_map(r.scope)),
      "requirements" => nil,
      "trace" => %{
        "trace_id" => r.trace.trace_id,
        "span_id" => r.trace.span_id,
        "parent_span_id" => r.trace.parent_span_id,
        "trace_flags" => "00",
        "tracestate" => nil,
        "metadata" => value(r.trace.metadata)
      },
      "operation" => %{
        "name" => op.name,
        "namespace" => op.namespace,
        "ref" => op.ref,
        "payload" => payload(op.payload)
      }
    }
  end

  def reply(
        %{
          "protocol" => 2,
          "kind" => "reply",
          "method" => method,
          "status" => "ok",
          "call_id" => id,
          "body" => body
        } = message,
        %{"method" => method, "call_id" => id}
      )
      when map_size(message) == 6 and is_map(body), do: {:ok, body}

  def reply(_, _), do: :error

  def settle(
        r,
        definition,
        sent,
        %{
          "status" => "completed",
          "result_validity" => "unchecked",
          "resource_safety" => "unassessed",
          "worker" => nil,
          "value" => value,
          "error" => error
        } = out
      )
      when map_size(out) == 9 do
    with true <-
           Enum.all?(
             ~w(request_id attempt_id trace),
             &(Map.fetch(out, &1) == Map.fetch(sent, &1))
           ),
         {:ok, value} <- unwrap(value),
         {:ok, receipt} <- receipt(r, value, error),
         :ok <- Outcome.validate(receipt) do
      case Authority.assess(r, definition, receipt) do
        %Outcome{} = outcome -> outcome
        _ -> :error
      end
    else
      _ -> :error
    end
  end

  def settle(_, _, _, _), do: :error

  defp receipt(request, value, nil), do: {:ok, Outcome.completed(request, value)}

  defp receipt(
         request,
         nil,
         %{"code" => code, "message" => message, "details" => details} = error
       )
       when map_size(error) == 3 and is_binary(code) and is_binary(message) do
    with {:ok, details} <- unwrap(details),
         true <- is_map(details) and not is_struct(details) do
      code = if code == "invalid_foreign_result", do: :invalid_foreign_result, else: code
      {:ok, Outcome.failed(request, Error.new(code, message, details))}
    else
      _ -> :error
    end
  end

  defp receipt(_, _, _), do: :error
end
