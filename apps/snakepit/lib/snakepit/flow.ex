defmodule Snakepit.Contract.Credit do
  @moduledoc "Cumulative consumption acknowledgment and absolute frame/byte window."
  @enforce_keys [:route, :attempt, :through_sequence, :frames, :bytes]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          route: Snakepit.Contract.Route.t(),
          attempt: binary(),
          through_sequence: non_neg_integer(),
          frames: non_neg_integer(),
          bytes: non_neg_integer()
        }
end

defmodule Snakepit.Contract.StreamEvent do
  @moduledoc "Data carries the next sequence. Terminal carries the last emitted sequence (zero for an empty stream)."
  @enforce_keys [:route, :attempt, :sequence, :kind, :payload]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          route: Snakepit.Contract.Route.t(),
          attempt: binary(),
          sequence: non_neg_integer(),
          kind: :data | :end | :error,
          payload: Snakepit.Value.t() | Snakepit.Contract.Error.t()
        }
end

defmodule Snakepit.Contract.Registration do
  @moduledoc "A host callback capability bound to one strict scope, with a bounded invocation budget."
  @enforce_keys [:id, :scope, :max_invocations]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          id: binary(),
          scope: Snakepit.Contract.Scope.t(),
          max_invocations: pos_integer()
        }
end

defmodule Snakepit.Contract.Callback do
  @moduledoc """
  A causal invocation of a session-scoped registration. The admission owner checks
  the authenticated connection's exact route, live parent attempt, scope, registration
  owner, independent callback quota, recursion and remaining budget before executing
  host code. Queueing a callback on a saturated ordinary worker slot can deadlock.
  Callback receipts have the same completed/rejected/unknown distinction as calls.
  """
  @enforce_keys [:id, :registration, :scope, :route, :parent_attempt, :remaining_ms, :payload]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          id: binary(),
          registration: binary(),
          scope: Snakepit.Contract.Scope.t(),
          route: Snakepit.Contract.Route.t(),
          parent_attempt: binary(),
          remaining_ms: non_neg_integer(),
          payload: Snakepit.Value.t()
        }
end

defmodule Snakepit.StreamWindow do
  @moduledoc """
  Receive window for one stream. Absolute credit plus a cumulative consumption
  acknowledgment is idempotent. Outstanding encoded byte charges are retained
  per unacknowledged sequence. Terminal has a separate, bounded control frame
  and declares the last sequence. It does not prove external side effects stopped.
  """
  alias Snakepit.Contract.{Credit, Error, StreamEvent}
  @enforce_keys [:route, :attempt, :max_frames, :max_bytes]
  defstruct [
    :route,
    :attempt,
    :max_frames,
    :max_bytes,
    :scope,
    frames: 0,
    bytes: 0,
    through: 0,
    last: 0,
    pending: %{},
    pending_bytes: 0,
    closed: false
  ]

  def new(route, attempt, frames, bytes, scope \\ nil)
      when is_integer(frames) and frames > 0 and is_integer(bytes) and bytes > 0 do
    %__MODULE__{
      route: route,
      attempt: attempt,
      max_frames: frames,
      max_bytes: bytes,
      scope: scope
    }
  end

  def grant(w, %Credit{} = c) do
    cond do
      w.closed ->
        error(:stream_closed)

      w.route != c.route or w.attempt != c.attempt ->
        error(:stale_attempt)

      not nonnegative?(c.frames) or not nonnegative?(c.bytes) ->
        error(:invalid_credit)

      c.frames > w.max_frames or c.bytes > w.max_bytes ->
        error(:credit_limit)

      not nonnegative?(c.through_sequence) or c.through_sequence > w.last ->
        error(:invalid_ack)

      c.through_sequence < w.through ->
        {:ok, w}

      true ->
        # The ordered channel cannot grant additional room by repeating a frame.
        pending = Map.reject(w.pending, fn {seq, _} -> seq <= c.through_sequence end)

        {:ok,
         %{
           w
           | frames: c.frames,
             bytes: c.bytes,
             through: c.through_sequence,
             pending: pending,
             pending_bytes: Enum.sum(Map.values(pending))
         }}
    end
  end

  def accept(w, %StreamEvent{} = e, encoded_data_bytes) do
    cond do
      w.closed ->
        error(:stream_closed)

      w.route != e.route or w.attempt != e.attempt ->
        error(:stale_attempt)

      not nonnegative?(encoded_data_bytes) ->
        error(:invalid_size)

      e.kind in [:end, :error] ->
        terminal(w, e, encoded_data_bytes)

      e.kind != :data ->
        error(:invalid_stream_event)

      e.sequence !== w.last + 1 or e.sequence > 18_446_744_073_709_551_615 ->
        error(:sequence)

      map_size(w.pending) + 1 > w.frames or w.pending_bytes + encoded_data_bytes > w.bytes ->
        error(:credit_limit)

      true ->
        with :ok <- scoped_payload(w, e.payload) do
          {:ok,
           %{
             w
             | last: e.sequence,
               pending: Map.put(w.pending, e.sequence, encoded_data_bytes),
               pending_bytes: w.pending_bytes + encoded_data_bytes
           }}
        end
    end
  end

  defp terminal(w, event, bytes) do
    cond do
      event.sequence !== w.last ->
        error(:sequence)

      bytes != 0 ->
        error(:invalid_stream_event)

      event.kind == :end ->
        with :ok <- scoped_payload(w, event.payload), do: {:ok, %{w | closed: true}}

      event.kind == :error and match?(%Error{}, event.payload) and
          Error.valid_guest?(event.payload) ->
        {:ok, %{w | closed: true}}

      true ->
        error(:invalid_stream_event)
    end
  end

  defp scoped_payload(w, value) do
    with :ok <- Snakepit.Value.validate(value) do
      if Snakepit.Value.scoped?(value, w.scope, w.route), do: :ok, else: error(:stale_handle)
    end
  end

  defp nonnegative?(n), do: is_integer(n) and n >= 0
  defp error(code), do: {:error, Error.new(code)}
end
