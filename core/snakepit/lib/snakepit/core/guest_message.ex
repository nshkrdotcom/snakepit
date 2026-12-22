defmodule Snakepit.Core.GuestMessage do
  @moduledoc "Linked serial guest message projections."
  alias Snakepit.Core.{Error, Outcome, Settlement, Value.Bytes}

  def value(%Snakepit.Core.Handle{} = h), do: tagged("handle", Snakepit.Core.Handle.to_map(h))
  def value(nil), do: %{"type" => "null"}
  def value(%Bytes{data: b}), do: tagged("bytes", b)
  def value(i) when is_integer(i), do: tagged("integer", Integer.to_string(i))
  def value(f) when is_float(f), do: tagged("float", f)
  def value(b) when is_boolean(b), do: tagged("boolean", b)
  def value(s) when is_binary(s), do: tagged("string", s)
  def value(l) when is_list(l), do: tagged("list", Enum.map(l, &value/1))

  def value(m) when is_map(m) and not is_struct(m),
    do: tagged("map", for({k, v} <- Enum.sort(m), do: [k, value(v)]))

  defp tagged(t, v), do: %{"type" => t, "value" => v}

  defp unwrap(%{"type" => "null"} = v) when map_size(v) == 1, do: nil

  defp unwrap(%{"type" => t, "value" => v} = m) when map_size(m) == 2 do
    case t do
      "handle" ->
        {:ok, h} = Snakepit.Core.Handle.from_map(v)
        h

      "bytes" when is_binary(v) ->
        %Bytes{data: v}

      "integer" when is_binary(v) and byte_size(v) <= 4096 ->
        i = String.to_integer(v)
        ^v = Integer.to_string(i)
        i

      "string" when is_binary(v) ->
        v

      "boolean" when is_boolean(v) ->
        v

      "float" when is_float(v) ->
        v

      "list" when is_list(v) ->
        Enum.map(v, &unwrap/1)

      "map" when is_list(v) ->
        result = Map.new(v, fn [k, x] when is_binary(k) -> {k, unwrap(x)} end)
        ^m = value(result)
        result
    end
  end

  def request(method, id, body),
    do: %{
      "protocol" => 2,
      "kind" => "request",
      "method" => method,
      "call_id" => id,
      "body" => body
    }

  def invocation(r, op, budget) do
    %{
      "request_id" => r.request_id,
      "attempt_id" => r.attempt_id,
      "budget_ms" => budget,
      "scope" => if(r.scope, do: Snakepit.Core.Scope.to_map(r.scope)),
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
        "payload" => value(op.payload)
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
        } = m,
        %{"method" => method, "call_id" => id}
      )
      when map_size(m) == 6, do: body

  def settle(
        r,
        definition,
        sent,
        %{
          "status" => "completed",
          "result_validity" => "unchecked",
          "resource_safety" => "unassessed",
          "worker" => nil,
          "value" => v,
          "error" => e
        } = out
      )
      when map_size(out) == 9 do
    true =
      Enum.all?(~w(request_id attempt_id trace), &(Map.fetch!(out, &1) == Map.fetch!(sent, &1)))

    receipt =
      case e do
        nil ->
          Outcome.completed(r, unwrap(v))

        %{"code" => code, "message" => msg, "details" => details} = error
        when map_size(error) == 3 and is_binary(code) and
               is_binary(msg) ->
          nil = unwrap(v)
          detail = unwrap(details)
          true = is_map(detail) and not is_struct(detail)
          Outcome.failed(r, Error.new(code, msg, detail))
      end

    true = Outcome.valid_for?(receipt, r)
    Settlement.assess(receipt, definition)
  end
end
