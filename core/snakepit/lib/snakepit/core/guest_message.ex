defmodule Snakepit.Core.GuestMessage do
  @moduledoc "Serial guest message projections."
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

  def protocol_version, do: 4

  def request(method, id, body, sequence),
    do: %{
      "protocol" => 4,
      "kind" => "request",
      "method" => method,
      "call_id" => id,
      "delivery_seq" => Integer.to_string(sequence),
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
          "protocol" => 4,
          "kind" => "reply",
          "method" => method,
          "status" => "ok",
          "call_id" => id,
          "delivery_seq" => sequence,
          "body" => body
        } = message,
        %{"method" => method, "call_id" => id, "delivery_seq" => sequence}
      )
      when map_size(message) == 7 and is_map(body), do: {:ok, body}

  def reply(
        %{
          "protocol" => 4,
          "kind" => "reply",
          "method" => method,
          "call_id" => id,
          "delivery_seq" => sequence,
          "status" => "error",
          "body" => %{"fence" => fence, "dispatch" => dispatch, "error" => error} = body
        } = message,
        %{"method" => method, "call_id" => id, "delivery_seq" => sequence}
      )
      when map_size(message) == 7 and map_size(body) == 3 and
             dispatch in ["not_dispatched", "possibly_dispatched"],
      do: {:refused, fence, dispatch, error}

  def reply(_, _), do: :error

  @limits %{
    "frame_bytes" => 8_388_608,
    "wire_nodes" => 131_072,
    "wire_depth" => 112,
    "metadata_field_bytes" => 1_048_576,
    "metadata_total_bytes" => 2_097_152,
    "value_nodes" => 10_000,
    "value_bytes" => 1_048_576,
    "value_depth" => 32,
    "argument_slots" => 64,
    "payload_handles" => 64,
    "live_handles" => 32,
    "scopes" => 1,
    "release_batch_handles" => 32
  }
  def limits, do: @limits

  def fence?(fence) when is_map(fence) do
    keys =
      ~w(worker_id authority_id authority_epoch domain_epoch session_id incarnation_id custody_ref)

    Enum.sort(Map.keys(fence)) == Enum.sort(keys) and
      Enum.all?(~w(worker_id authority_id), &Snakepit.Core.Contract.id?(fence[&1])) and
      Enum.all?(~w(authority_epoch domain_epoch session_id incarnation_id), &nonce?(fence[&1])) and
      fence["domain_epoch"] == fence["incarnation_id"] and custody_ref?(fence["custody_ref"])
  end

  def fence?(_), do: false

  def valid_trace?(trace) do
    nonce?(trace.trace_id) and nonzero_hex?(trace.span_id, 16) and
      (is_nil(trace.parent_span_id) or nonzero_hex?(trace.parent_span_id, 16))
  end

  def nonce?(v), do: nonzero_hex?(v, 32)

  defp nonzero_hex?(v, size),
    do:
      is_binary(v) and byte_size(v) == size and v != String.duplicate("0", size) and
        Regex.match?(~r/\A[0-9a-f]+\z/, v)

  def digest?(v), do: is_binary(v) and Regex.match?(~r/\A[0-9a-f]{64}\z/, v)
  def custody_ref?(nil), do: true

  def custody_ref?(%{"provider" => provider, "identity_sha256" => digest} = ref),
    do: map_size(ref) == 2 and Snakepit.Core.Contract.id?(provider) and digest?(digest)

  def custody_ref?(_), do: false

  def hello_reply?(body, sent) when is_map(body) do
    keys =
      ~w(client_id fence release_id deployment_sha256 codec_version access_profile session_principal capabilities limits session_grant grant_remaining_ms hard_remaining_ms launch_proof)

    fence = body["fence"]

    Enum.sort(Map.keys(body)) == Enum.sort(keys) and fence?(fence) and
      Enum.all?(~w(worker_id authority_id authority_epoch custody_ref), &(fence[&1] == sent[&1])) and
      Enum.all?(
        ~w(client_id release_id deployment_sha256 codec_version access_profile session_principal),
        &(body[&1] == sent[&1])
      ) and
      (is_nil(body["launch_proof"]) or digest?(body["launch_proof"])) and
      limits_selected?(body["limits"], sent["limits"]) and
      is_map(body["capabilities"]) and map_size(body["capabilities"]) == 3 and
      Enum.all?(sent["required_capabilities"], &(body["capabilities"][&1] == true)) and
      Enum.all?(
        ~w(grant_remaining_ms hard_remaining_ms),
        &(is_integer(body[&1]) and body[&1] in 1..86_400_000)
      ) and
      body["session_grant"]["mode"] == sent["session_grant"]["mode"] and
      body["session_grant"]["cleanup_reserve_ms"] == sent["session_grant"]["cleanup_reserve_ms"] and
      body["session_grant"]["ttl_ms"] == sent["session_grant"]["ttl_ms"] and
      Enum.all?(
        ~w(hard_ms grant_ms),
        &(is_integer(body["session_grant"][&1]) and body["session_grant"][&1] > 0 and
            body["session_grant"][&1] <= sent["session_grant"][&1])
      )
  end

  def hello_reply?(_, _), do: false

  defp limits_selected?(chosen, requested) when is_map(chosen) and is_map(requested),
    do:
      Enum.sort(Map.keys(chosen)) == Enum.sort(Map.keys(@limits)) and
        Enum.all?(chosen, fn {key, value} ->
          is_integer(value) and value >= 0 and value <= requested[key]
        end)

  defp limits_selected?(_, _), do: false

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
