defmodule Snakepit.GRPC.Codec do
  @moduledoc """
  Bounded channel frames and the neutral Core contract.

  Limits apply to the complete uncompressed gRPC frame, before JSON decoding,
  then independently to each portable value. Wire keys and peer error codes
  remain binaries; decoding never creates atoms.
  """
  alias Snakepit.Channel.Frame
  alias Snakepit.Core.{Contract, Error, Outcome, Request, Scope, Trace, Value}

  @maximum 8_388_608
  @pool_limits [max_depth: 4, max_items: 64, max_bytes: 4096]
  @outcome_keys ~w(status request_id attempt_id trace value error worker)

  def maximum, do: @maximum

  def frame(map, maximum \\ @maximum) when is_map(map) do
    with {:ok, body} <- Jason.encode(map, maps: :strict),
         :ok <- bounded(body, maximum),
         :ok <- scan(body, 0, false, false) do
      {:ok, %Frame{protocol: 1, body: body}}
    else
      _ -> error(:invalid_frame, "Envelope exceeds bounds or cannot be encoded")
    end
  end

  def unframe(frame, maximum \\ @maximum)

  def unframe(%Frame{protocol: 1, body: body} = frame, maximum) when is_binary(body) do
    with true <- byte_size(Frame.encode(frame)) + 5 <= maximum,
         :ok <- bounded(body, maximum),
         :ok <- scan(body, 0, false, false),
         {:ok, ordered} <- Jason.decode(body, objects: :ordered_objects, strings: :copy),
         {:ok, map} when is_map(map) <- plain(ordered) do
      {:ok, map}
    else
      _ -> error(:invalid_frame, "Peer sent an unsupported, malformed or oversized frame")
    end
  rescue
    _ -> error(:invalid_frame, "Peer frame could not be decoded")
  end

  def unframe(_, _), do: error(:invalid_frame, "Unsupported frame protocol")

  def frame_size(0), do: 7

  def frame_size(body_bytes) when is_integer(body_bytes) and body_bytes > 0,
    do: 8 + varint_size(body_bytes) + body_bytes

  defp varint_size(value) when value < 128, do: 1
  defp varint_size(value), do: 1 + varint_size(div(value, 128))

  defp bounded(body, maximum) do
    if frame_size(byte_size(body)) <= maximum, do: :ok, else: :error
  end

  def request(%Request{operation: %Snakepit.Core.Operation{}} = request) do
    with :ok <- Request.validate(request),
         true <- request.budget_ms <= 86_400_000,
         {:ok, payload} <- Value.encode(request.operation.payload),
         {:ok, trace} <- encode_trace(request.trace),
         {:ok, scope} <- encode_scope(request.scope) do
      {:ok,
       %{
         "request_id" => request.request_id,
         "attempt_id" => request.attempt_id,
         "budget_ms" => request.budget_ms,
         "operation" => %{
           "namespace" => request.operation.namespace,
           "name" => request.operation.name,
           "ref" => request.operation.ref,
           "payload" => payload
         },
         "trace" => trace,
         "scope" => scope
       }}
    else
      {:error, %Error{}} = error -> error
      _ -> error(:invalid_request, "Request exceeds the channel budget limit")
    end
  end

  def request(_), do: error(:invalid_request, "Expected a Core Request")

  def hello(map, worker_id, lease_ms, maximum) when is_map(map) do
    with true <-
           keys?(
             map,
             ~w(worker_id incarnation_id session_id lease_ms max_frame_bytes body_contract capabilities)
           ),
         true <- map["worker_id"] == worker_id,
         true <- map["body_contract"] == "snakepit.body/3",
         true <- Contract.id?(map["incarnation_id"]) and Contract.id?(map["session_id"]),
         true <- map["lease_ms"] === lease_ms and map["max_frame_bytes"] === maximum,
         {:ok, capabilities} when is_map(capabilities) <- Value.decode(map["capabilities"]),
         true <- capabilities["capability_schema"] == "snakepit.capabilities/1",
         true <- is_map(capabilities["operations"]) do
      {:ok,
       %{worker_id: worker_id, incarnation_id: map["incarnation_id"], capabilities: capabilities},
       map["session_id"]}
    else
      _ -> error(:invalid_hello, "Guest identity, capabilities or limits do not match")
    end
  end

  def hello(_, _, _, _), do: error(:invalid_hello, "Expected a hello envelope")

  def fence(map, expected) when is_map(map) and is_map(expected) do
    if Enum.all?(~w(worker_id incarnation_id session_id), &(map[&1] == expected[&1])),
      do: :ok,
      else: error(:peer_changed, "Authenticated peer or session fence changed")
  end

  def fence(_, _), do: error(:peer_changed, "Expected a fenced peer response")

  def outcome(map, %Request{} = request, peer) when is_map(map) do
    with true <- keys?(map, @outcome_keys),
         {:ok, status} <- status(map["status"]),
         {:ok, trace} <- decode_trace(map["trace"]),
         {:ok, value} <- Value.decode(map["value"]),
         {:ok, failure} <- decode_error(map["error"]),
         true <-
           map["worker"] == %{
             "worker_id" => peer.worker_id,
             "incarnation_id" => peer.incarnation_id
           } do
      result = %Outcome{
        status: status,
        request_id: map["request_id"],
        attempt_id: map["attempt_id"],
        trace: trace,
        value: value,
        error: failure,
        worker: %{worker_id: peer.worker_id, incarnation_id: peer.incarnation_id}
      }

      if Outcome.valid_for?(result, request),
        do: {:ok, result},
        else: error(:invalid_outcome, "Outcome does not match the dispatched request")
    else
      _ -> error(:invalid_outcome, "Peer result has invalid identity, trace, value or status")
    end
  end

  def outcome(_, _, _), do: error(:invalid_outcome, "Expected a Core outcome envelope")

  def keys?(map, keys), do: is_map(map) and MapSet.new(Map.keys(map)) == MapSet.new(keys)

  defp status("rejected"), do: {:ok, :rejected}
  defp status("completed"), do: {:ok, :completed}
  defp status("unknown"), do: {:ok, :unknown}
  defp status(_), do: :error

  defp encode_trace(trace) do
    with {:ok, metadata} <- Value.encode(trace.metadata, Trace.metadata_limits()) do
      {:ok,
       %{
         "trace_id" => trace.trace_id,
         "span_id" => trace.span_id,
         "parent_span_id" => trace.parent_span_id,
         "metadata" => metadata
       }}
    end
  end

  defp decode_trace(map) when is_map(map) do
    with true <- keys?(map, ~w(trace_id span_id parent_span_id metadata)),
         {:ok, metadata} <- Value.decode(map["metadata"], Trace.metadata_limits()) do
      trace = %Trace{
        trace_id: map["trace_id"],
        span_id: map["span_id"],
        parent_span_id: map["parent_span_id"],
        metadata: metadata
      }

      with :ok <- Trace.validate(trace), do: {:ok, trace}
    else
      _ -> error(:invalid_trace, "Trace is malformed or oversized")
    end
  end

  defp decode_trace(_), do: error(:invalid_trace, "Expected a trace")
  defp encode_scope(nil), do: {:ok, nil}

  defp encode_scope(%Scope{} = scope) do
    with {:ok, pool} <- Value.encode(scope.pool, @pool_limits),
         do: {:ok, scope |> Scope.to_map() |> Map.put("pool", pool)}
  end

  defp decode_error(nil), do: {:ok, nil}

  defp decode_error(map) when is_map(map) do
    with true <- keys?(map, ~w(code message details)),
         true <- Contract.id?(map["code"]),
         true <- is_binary(map["message"]) and byte_size(map["message"]) <= 4096,
         {:ok, details} <- Value.decode(map["details"]) do
      {:ok, Error.new(map["code"], map["message"], details)}
    else
      _ -> error(:invalid_error, "Error envelope is malformed or oversized")
    end
  end

  defp decode_error(_), do: error(:invalid_error, "Expected an error envelope")
  defp error(code, message), do: {:error, Error.new(code, message)}

  # Bound structural nesting before allocating a JSON tree. Brackets inside
  # quoted strings and escaped quotes do not affect nesting.
  defp scan(<<>>, 0, false, false), do: :ok
  defp scan(<<>>, _, _, _), do: :error
  defp scan(<<_char, rest::binary>>, depth, true, true), do: scan(rest, depth, true, false)
  defp scan(<<92, rest::binary>>, depth, true, false), do: scan(rest, depth, true, true)
  defp scan(<<34, rest::binary>>, depth, true, false), do: scan(rest, depth, false, false)
  defp scan(<<_char, rest::binary>>, depth, true, false), do: scan(rest, depth, true, false)
  defp scan(<<34, rest::binary>>, depth, false, false), do: scan(rest, depth, true, false)

  defp scan(<<char, rest::binary>>, depth, false, false) when char in [91, 123] and depth < 128,
    do: scan(rest, depth + 1, false, false)

  defp scan(<<char, _rest::binary>>, _depth, false, false) when char in [91, 123], do: :error

  defp scan(<<char, rest::binary>>, depth, false, false) when char in [93, 125] and depth > 0,
    do: scan(rest, depth - 1, false, false)

  defp scan(<<char, _rest::binary>>, _depth, false, false) when char in [93, 125], do: :error

  defp scan(<<char, rest::binary>>, depth, false, false) when char == ?- or char in ?0..?9,
    do: scan_number(rest, depth, 1)

  defp scan(<<_char, rest::binary>>, depth, false, false), do: scan(rest, depth, false, false)

  defp scan_number(_, _, n) when n > 64, do: :error

  defp scan_number(<<char, rest::binary>>, depth, n)
       when char in [?-, ?+, ?., ?e, ?E, ?0, ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9],
       do: scan_number(rest, depth, n + 1)

  defp scan_number(rest, depth, _), do: scan(rest, depth, false, false)

  defp plain(%Jason.OrderedObject{values: pairs}) do
    Enum.reduce_while(pairs, {:ok, %{}}, fn {key, value}, {:ok, result} ->
      case {Map.has_key?(result, key), plain(value)} do
        {false, {:ok, decoded}} -> {:cont, {:ok, Map.put(result, key, decoded)}}
        _ -> {:halt, :error}
      end
    end)
  end

  defp plain(values) when is_list(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, result} ->
      case plain(value) do
        {:ok, decoded} -> {:cont, {:ok, [decoded | result]}}
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  defp plain(value), do: {:ok, value}
end
