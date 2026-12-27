defmodule Snakepit.Core.GuestMessage do
  @moduledoc "Linked serial guest message projections."
  alias Snakepit.Core.{Authority, Error, Handle, Outcome, Scope, Value, Value.Bytes}

  def value(value) do
    :ok = Value.validate(value)
    encode_value(value)
  end

  defp encode_value(%Handle{} = h),
    do: tagged("handle", Handle.to_map(h))

  defp encode_value(%Value.Extension{} = v),
    do: %{
      "type" => "extension",
      "namespace" => v.namespace,
      "name" => v.name,
      "value" => encode_value(v.value)
    }

  defp encode_value(nil), do: %{"type" => "null"}
  defp encode_value(%Bytes{data: b}), do: tagged("bytes", b)
  defp encode_value(i) when is_integer(i), do: tagged("integer", Integer.to_string(i))
  defp encode_value(f) when is_float(f), do: tagged("float", f)
  defp encode_value(b) when is_boolean(b), do: tagged("boolean", b)
  defp encode_value(s) when is_binary(s), do: tagged("string", s)
  defp encode_value(l) when is_list(l), do: tagged("list", Enum.map(l, &encode_value/1))

  defp encode_value(m) when is_map(m) and not is_struct(m),
    do: tagged("map", for({k, v} <- Enum.sort(m), do: [k, encode_value(v)]))

  defp tagged(t, v), do: %{"type" => t, "value" => v}

  @doc "Validate a guest value using the neutral semantic budgets."
  def unwrap(value) do
    case Value.decode(portable(value, 0)) do
      {:ok, decoded} -> {:ok, decoded}
      _ -> :error
    end
  rescue
    _ in [ArgumentError, FunctionClauseError, MatchError, ErlangError] -> :error
  end

  defp portable(_, depth) when depth > 64, do: raise(ArgumentError, "value depth")

  defp portable(%{"type" => "bytes", "value" => bytes} = value, _)
       when map_size(value) == 2 and is_binary(bytes),
       do: %{value | "value" => Base.encode64(bytes)}

  defp portable(value, depth) when is_map(value),
    do: Map.new(value, fn {key, child} -> {key, portable(child, depth + 1)} end)

  defp portable(value, depth) when is_list(value), do: Enum.map(value, &portable(&1, depth + 1))
  defp portable(value, _), do: value

  def request(method, id, body),
    do: %{
      "protocol" => 2,
      "kind" => "request",
      "method" => method,
      "call_id" => id,
      "body" => body
    }

  defp payload(%Snakepit.Core.Operation.Slots{values: slots}) do
    :ok = Value.validate_slots(slots)
    tagged("slots", for({key, item} <- Enum.sort(slots), do: [key, encode_value(item)]))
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
