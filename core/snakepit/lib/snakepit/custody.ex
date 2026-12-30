defmodule Snakepit.Custody do
  @moduledoc """
  Asynchronous physical custody port for the serial guest. Tokens are local
  effect identities. Acceptance is separate from completion and cleanup proof.
  Adapter state, native tickets and recovery records never enter guest policy.
  """
  alias Snakepit.Core.{Error, Trace}
  @type token :: reference()
  @type deadline :: integer()
  @type state :: term()
  @type identity :: map() | nil
  @type stream :: %{next: non_neg_integer(), ack: non_neg_integer(), evidence: map()}
  @type facts :: %{
          identity: map(),
          freshness: :authoritative | :stale,
          containment_actual: atom() | nil,
          phase: atom(),
          os_pid: pos_integer() | nil,
          cleanup: term(),
          stdin: map(),
          stdout: stream(),
          stderr: stream(),
          lease: map() | nil,
          root_exit: term(),
          final: map() | nil,
          event_seq: non_neg_integer(),
          attached?: boolean(),
          startup_operation: term(),
          retained_bytes: non_neg_integer()
        }
  @type failure :: %{
          reason: Error.t(),
          effect: :not_applied | :possible | :applied,
          pending: [token()],
          identity: identity()
        }
  @type command ::
          :monitor
          | :status
          | :cancel
          | :kill
          | :close_stdin
          | {:ack_monitor, reference(), non_neg_integer()}
          | {:demonitor, reference()}
          | {:read, :stdout | :stderr, non_neg_integer(), pos_integer()}
          | {:ack, :stdout | :stderr, non_neg_integer()}
          | {:write, binary(), non_neg_integer(), binary()}
          | {:await_write, binary()}
          | {:write_status, binary()}
          | {:renew, pos_integer()}
          | {:wait, :final}
          | {:retire, map()}
  @type event ::
          {:accepted, token()}
          | {:acquired, token(), facts()}
          | {:result, token(), atom(), term()}
          | {:failed, token(), failure()}
          | {:lost, failure()}
          | {:retired, token(), map()}
          | {:observation, reference(), non_neg_integer(), facts()}
  @type transition :: {state(), [event()]}
  @callback begin(map(), binary(), deadline(), token()) :: transition()
  @callback command(state(), token(), command(), deadline(), term()) :: transition()
  @callback message(state(), term()) :: :unmatched | transition()
  @callback terminate(state()) :: :ok

  @doc false
  def trace_context(nil), do: {:ok, nil}

  def trace_context(%Trace{} = trace) do
    with {:ok, trace_id} <- trace_id(trace.trace_id, 16),
         {:ok, span_id} <- trace_id(trace.span_id, 8),
         {:ok, parent} <- parent_span(trace.parent_span_id) do
      {:ok, %{trace_id: trace_id, span_id: span_id, parent_span_id: parent}}
    else
      _ -> {:error, Error.new(:invalid_trace)}
    end
  end

  def trace_context(_), do: {:error, Error.new(:invalid_trace)}

  defp parent_span(nil), do: {:ok, nil}
  defp parent_span(value), do: trace_id(value, 8)

  defp trace_id(value, bytes) when is_binary(value) and byte_size(value) == bytes * 2 do
    with {:ok, raw} <- Base.decode16(value, case: :lower),
         true <- raw != :binary.copy(<<0>>, bytes),
         do: {:ok, raw}
  end

  defp trace_id(_, _), do: :error

  @doc false
  def failure(error, effect, pending, identity) do
    reason =
      case error do
        %Error{} = value ->
          value

        %{code: code, stage: stage, retry: retry} = value ->
          native_error(value, code, stage, retry)

        code when is_atom(code) ->
          Error.new(code)

        _ ->
          Error.new(:custody_failed)
      end

    %{reason: reason, effect: effect, pending: pending, identity: identity}
  end

  defp native_error(value, code, stage, retry) do
    details = %{
      "native_code" => to_string(code),
      "stage" => to_string(stage),
      "retry" => to_string(retry)
    }

    details =
      if is_binary(Map.get(value, :operation_id)),
        do: Map.put(details, "operation_id", Base.encode16(value.operation_id, case: :lower)),
        else: details

    details =
      Enum.reduce(
        [{"outcome", "native_outcome"}, {"reason", "native_reason"}],
        details,
        fn {key, name}, acc ->
          field = if is_map(Map.get(value, :detail)), do: value.detail[key]

          if is_binary(field) and byte_size(field) <= 256 and String.valid?(field),
            do: Map.put(acc, name, field),
            else: acc
        end
      )

    Error.new(:custody_failed, "Physical custody operation failed", details)
  end

  @doc false
  def effect(%{detail: %{effect: :not_applied}}), do: :not_applied

  def effect(%{
        code: code,
        stage: :start,
        retry: :never,
        operation_id: <<_::128>> = operation,
        detail: %{"operation" => wire, "outcome" => outcome, "reason" => reason}
      }) do
    if wire == Base.encode16(operation, case: :lower) and
         {code, reason, outcome} in [
           {:unsupported_capability, "startup_profile", "refused"},
           {:spawn_failed, "no_root_acquired", "refused"},
           {:spawn_failed, "no_root_acquired", "no_execution"}
         ], do: :not_applied, else: :possible
  end

  def effect(%{retry: :safe}), do: :not_applied
  def effect(_), do: :possible

  @doc false
  def plain(%_{} = value), do: plain(Map.from_struct(value))
  def plain(value) when is_map(value), do: Map.new(value, fn {k, v} -> {k, plain(v)} end)
  def plain(value) when is_list(value), do: Enum.map(value, &plain/1)

  def plain(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&plain/1) |> List.to_tuple()

  def plain(value), do: value

  @doc false
  def identity(handle) do
    plain(handle) |> Map.take([:id, :incarnation, :namespace, :host])
  end

  @doc false
  def facts(status, identity) when is_map(status) and is_map(identity) do
    status = plain(status)

    with true <- status[:id] == identity[:id] and status[:incarnation] == identity[:incarnation],
         true <- status[:freshness] in [:authoritative, :stale],
         {:ok, stdout} <- stream(get_in(status, [:streams, "stdout"])),
         {:ok, stderr} <- stream(get_in(status, [:streams, "stderr"])) do
      {:ok,
       %{
         identity: Map.put(identity, :attachment_epoch, status[:attachment_epoch]),
         freshness: status.freshness,
         containment_actual: status[:containment_actual],
         phase: status[:phase],
         os_pid: status[:pid],
         cleanup: status[:cleanup],
         stdin:
           Map.take(status, [
             :accepted_input,
             :written_input,
             :stdin_closed?,
             :stdin_close_requested?
           ]),
         stdout: stdout,
         stderr: stderr,
         lease: status[:lease],
         root_exit: status[:root_exit],
         final: status[:final],
         event_seq: status[:event_seq],
         attached?: status[:attached?],
         startup_operation: status[:startup_operation],
         retained_bytes: status[:retained_bytes]
       }}
    else
      _ -> :error
    end
  end

  def facts(_, _), do: :error

  defp stream(map) when is_map(map) do
    with {:ok, next} <- cursor(map["next"]), {:ok, ack} <- cursor(map["ack"]) do
      {:ok, %{next: next, ack: ack, evidence: map}}
    end
  end

  defp stream(_), do: :error
  defp cursor(value) when is_integer(value) and value >= 0, do: {:ok, value}

  defp cursor(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} when number >= 0 ->
        if Integer.to_string(number) == value, do: {:ok, number}, else: :error

      _ ->
        :error
    end
  end

  defp cursor(_), do: :error

  # Both providers correlate the same channel commands. Keep the original
  # command for receipt validation, independently of the transport tag.
  @doc false
  def channel_command({:write, id, offset, bytes}),
    do:
      {{:write, bytes, [op_id: id, expected_offset: offset]},
       {:write, id, offset, byte_size(bytes)}}

  def channel_command({:start, _} = command), do: {command, :start}
  def channel_command(command), do: {command, command}

  @doc false
  def complete(state, token, command, result) do
    case result(command, result, state.facts || %{identity: state.identity}) do
      {:ok, kind, value} ->
        next =
          case kind do
            :monitor -> %{state | subscription: value.subscription}
            :final -> %{state | final: value}
            :status -> %{state | facts: value}
            _ -> state
          end

        {next, [{:result, token, kind, value}]}

      {:error, error} ->
        {:error, error, effect(error)}

      _ ->
        {:error, :invalid_custody_reply, :possible}
    end
  end

  @doc false
  def lost(state, error),
    do:
      {state,
       [
         {:lost,
          failure(
            error,
            :possible,
            Enum.map(state.commands, fn {_, {t, _, _, _}} -> t end),
            state.identity
          )}
       ]}

  @doc false
  def result(:monitor, {:ok, subscription}, facts) when is_reference(subscription),
    do: {:ok, :monitor, %{subscription: subscription, observation: facts}}

  def result({:ack_monitor, _, _}, :ok, _), do: {:ok, :ack_monitor, :ok}
  def result({:demonitor, _}, :ok, _), do: {:ok, :demonitor, :ok}

  def result({:ack, channel, cursor}, :ok, _),
    do: {:ok, :ack, %{channel: channel, cursor: cursor}}

  def result({:read, channel, cursor, maximum}, {:ok, read}, _) when is_map(read) do
    read = plain(read)

    if read[:channel] == channel and read[:cursor] == cursor and is_binary(read[:data]) and
         byte_size(read.data) <= maximum and
         (is_nil(read[:truncation]) or
            (read[:truncation] in [:read_failure, :drain_timeout] and read[:eof?] == true and
               read.data == "" and read[:gap] == nil and read[:next_cursor] == cursor)),
       do:
         {:ok, :read,
          Map.take(read, [:channel, :cursor, :next_cursor, :data, :eof?, :gap, :truncation])},
       else: :error
  end

  def result({:write, id, offset, bytes}, {:ok, receipt}, _) when is_map(receipt) do
    receipt = plain(receipt)

    if receipt[:op_id] == id and receipt[:input_offset] == offset and
         receipt[:accepted_bytes] == byte_size(bytes),
       do: {:ok, :write, Map.put(receipt, :submitted_bytes, byte_size(bytes))},
       else: :error
  end

  def result({op, id}, {:ok, receipt}, _)
      when op in [:await_write, :write_status] and is_map(receipt) do
    receipt = plain(receipt)
    if receipt[:op_id] == id, do: {:ok, :write_receipt, receipt}, else: :error
  end

  def result(:close_stdin, {:ok, _}, _), do: {:ok, :close_stdin, :ok}

  def result({:renew, sequence}, {:ok, %{"remaining_ms" => remaining}}, _)
      when is_integer(remaining) and remaining > 0,
      do: {:ok, :renew, %{sequence: sequence, remaining_ms: remaining}}

  def result(:status, {:ok, status}, facts), do: status_result(status, facts)
  def result(op, {:ok, receipt}, _) when op in [:cancel, :kill], do: {:ok, :stop, plain(receipt)}

  def result({:wait, :final}, {:ok, final}, %{identity: identity}) when is_map(final) do
    final = plain(final)

    if final[:id] == identity[:id] and final[:incarnation] == identity[:incarnation],
      do: {:ok, :final, final},
      else: :error
  end

  def result(_, {:error, error}, _), do: {:error, error}
  def result(_, _, _), do: :error

  defp status_result(status, %{identity: identity}) do
    with {:ok, facts} <- facts(status, identity), do: {:ok, :status, facts}
  end

  defp status_result(_, _), do: :error
end
