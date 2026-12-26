defmodule Snakepit.Core.Session do
  @moduledoc """
  Optional concurrent session profile. Host approval intersects guest offers.
  Stream zero carries session control. Positive IDs increase per initiator and
  never wrap within an authenticated epoch. Sequence is per stream and sender.
  All data including attachments spends both item and byte credit. A bounded
  independent control reserve keeps cancellation, lease and release live.
  """
  alias Snakepit.Core.Error

  defmodule Lane do
    @moduledoc "Concurrency and cancellation bounds for one session lane."
    @enforce_keys [:id, :max_in_flight, :max_pending_bytes, :affinity, :on_cancel]
    defstruct @enforce_keys
  end

  defmodule Offer do
    @moduledoc "Session capabilities and limits offered by one peer."
    @enforce_keys [
      :epoch,
      :release_id,
      :lanes,
      :codecs,
      :representations,
      :max_frame_bytes,
      :max_pending_bytes,
      :max_items,
      :control_bytes
    ]
    defstruct @enforce_keys ++ [initiators: [:host], attachments: []]
    @type t :: %__MODULE__{}
  end

  defmodule Selection do
    @moduledoc "Session capabilities and limits accepted by both peers."
    @enforce_keys [
      :epoch,
      :release_id,
      :codec,
      :representations,
      :lanes,
      :max_frame_bytes,
      :max_pending_bytes,
      :max_items,
      :control_bytes,
      :initiators,
      :attachments
    ]
    defstruct @enforce_keys
    @type t :: %__MODULE__{}
  end

  defmodule Key do
    @moduledoc "Stream identity within an authenticated session epoch."
    @enforce_keys [:epoch, :initiator, :stream_id]
    defstruct @enforce_keys
    @type t :: %__MODULE__{epoch: binary(), initiator: :host | :guest, stream_id: pos_integer()}
  end

  defmodule Frame do
    @moduledoc "Sequenced session message with its item and byte charges."
    @enforce_keys [:epoch, :initiator, :stream_id, :sequence, :kind]
    defstruct @enforce_keys ++ [:lane, :attempt_id, :payload, :attachment, items: 0, bytes: 0]

    @type kind ::
            :hello
            | :accept
            | :open
            | :data
            | :attachment
            | :gap
            | :credit
            | :cancel
            | :cancel_ack
            | :terminal
            | :quiescent
            | :release
            | :lease
            | :revoke
            | :close
    @type t :: %__MODULE__{kind: kind()}
  end

  defmodule Delivery do
    @moduledoc "Single-use handoff scoped to live owner and attempt. Never a guest frame."
    @enforce_keys [:key, :attempt_id, :owner, :token, :outcome]
    defstruct @enforce_keys
  end

  @type command ::
          {:credit, Key.t(), pos_integer(), pos_integer()}
          | {:cancel, Key.t()}
          | {:confirm, Key.t(), binary()}
          | {:release, Key.t(), binary()}
  @type event ::
          {:opened, Key.t(), binary(), binary()}
          | {:received, Frame.t()}
          | {:written, Key.t(), non_neg_integer()}
          | {:expired, Key.t()}
          | {:owner_down, Key.t()}
          | {:control, command()}
          | :lost
  @type effect ::
          {:send, Frame.t()}
          | {:deliver, struct()}
          | {:release_slot, Key.t()}
          | {:isolate, Key.t() | :session}
          | {:settle_unknown, Key.t()}

  @spec negotiate(Offer.t(), Offer.t()) :: {:ok, Selection.t()} | {:error, Error.t()}
  def negotiate(%Offer{} = a, %Offer{} = b) do
    common = fn xs, ys -> Enum.filter(xs, &(&1 in ys)) end

    lanes =
      for x <- a.lanes,
          y <- b.lanes,
          x.id == y.id,
          x.affinity == y.affinity,
          x.on_cancel == y.on_cancel do
        %{
          x
          | max_in_flight: min(x.max_in_flight, y.max_in_flight),
            max_pending_bytes: min(x.max_pending_bytes, y.max_pending_bytes)
        }
      end

    with true <- a.epoch == b.epoch and a.release_id == b.release_id and lanes != [],
         [codec | _] <- common.(a.codecs, b.codecs),
         [_ | _] = reps <- common.(a.representations, b.representations),
         [_ | _] = initiators <- common.(a.initiators, b.initiators),
         true <- length(Enum.uniq_by(lanes, & &1.id)) == length(lanes),
         true <-
           Enum.all?([a, b], fn offer ->
             Enum.all?(
               [
                 offer.max_pending_bytes,
                 offer.max_frame_bytes,
                 offer.max_items,
                 offer.control_bytes
               ],
               &(is_integer(&1) and &1 > 0)
             )
           end),
         true <- Enum.all?(lanes, &(&1.max_in_flight > 0 and &1.max_pending_bytes > 0)) do
      {:ok,
       %Selection{
         epoch: a.epoch,
         release_id: a.release_id,
         codec: codec,
         representations: reps,
         initiators: initiators,
         attachments: common.(a.attachments, b.attachments),
         lanes: lanes,
         max_frame_bytes: min(a.max_frame_bytes, b.max_frame_bytes),
         max_items: min(a.max_items, b.max_items),
         max_pending_bytes: min(a.max_pending_bytes, b.max_pending_bytes),
         control_bytes: min(a.control_bytes, b.control_bytes)
       }}
    else
      _ -> {:error, Error.new(:incompatible_session)}
    end
  end

  def start(%Selection{} = selection), do: {:ok, %{selection: selection, streams: %{}, high: %{}}}

  def step(%{selection: p} = s, {:opened, %Key{} = key, lane, attempt}) do
    with true <-
           is_binary(attempt) and byte_size(attempt) in 1..128 and is_integer(key.stream_id) and
             key.epoch == p.epoch and key.initiator in p.initiators and
             key.stream_id > Map.get(s.high, key.initiator, 0),
         %Lane{} = l <- Enum.find(p.lanes, &(&1.id == lane)),
         true <- Enum.count(s.streams, fn {_, x} -> x.lane == lane end) < l.max_in_flight do
      entry = %{
        lane: lane,
        attempt: attempt,
        sequence: 0,
        items: 0,
        bytes: 0,
        limit: l.max_pending_bytes,
        offset: 0,
        phase: :open
      }

      {:ok,
       %{
         s
         | streams: Map.put(s.streams, key, entry),
           high: Map.put(s.high, key.initiator, key.stream_id)
       }, []}
    else
      _ -> {:error, Error.new(:invalid_stream)}
    end
  end

  def step(s, {:control, {:credit, key, n, b}})
      when is_integer(n) and is_integer(b) and n > 0 and b > 0 do
    change(s, key, fn x ->
      {items, bytes, lane_bytes} =
        credit_totals(s, x, n, b)

      if x.phase == :open and items <= s.selection.max_items and
           bytes <= s.selection.max_pending_bytes and lane_bytes <= x.limit,
         do: %{x | items: x.items + n, bytes: x.bytes + b}
    end)
  end

  def step(s, {:control, {:cancel, key}}),
    do: change(s, key, fn x -> if x.phase == :open, do: %{x | phase: :cancelling} end)

  def step(s, {:received, %Frame{epoch: epoch}}) when epoch != s.selection.epoch, do: {:ok, s, []}

  def step(s, {:received, %Frame{} = f}) do
    key = %Key{epoch: f.epoch, initiator: f.initiator, stream_id: f.stream_id}

    change(s, key, fn x ->
      if f.attempt_id == x.attempt and f.sequence == x.sequence + 1 do
        x = %{x | sequence: f.sequence}

        receive_frame(x, f, s)
      end
    end)
  end

  def step(_, _), do: {:error, Error.new(:unsupported_event)}

  defp credit_totals(s, x, n, b) do
    Enum.reduce(s.streams, {n, b, b}, fn {_, stream}, {i, total, lane} ->
      {i + stream.items, total + stream.bytes,
       if(stream.lane == x.lane, do: lane + stream.bytes, else: lane)}
    end)
  end

  defp receive_frame(x, f, s) do
    case f.kind do
      :attachment when x.phase == :open and x.items > 0 and is_binary(f.payload) ->
        receive_attachment(x, f, s)

      :cancel_ack when x.phase == :cancelling ->
        %{x | phase: :acknowledged}

      :terminal when x.phase != :terminal ->
        %{x | phase: :terminal}

      :quiescent when x.phase == :terminal ->
        :release

      _ ->
        nil
    end
  end

  defp receive_attachment(x, f, s) do
    a = f.attachment
    n = byte_size(f.payload)

    if a.offset == x.offset and n <= x.bytes and n <= s.selection.max_frame_bytes and
         a.representation in s.selection.attachments and
         a.offset + n <= a.total_bytes and a.final == (a.offset + n == a.total_bytes),
       do: %{x | items: x.items - 1, bytes: x.bytes - n, offset: x.offset + n}
  end

  defp change(s, key, fun) do
    case Map.has_key?(s.streams, key) && fun.(s.streams[key]) do
      :release -> {:ok, %{s | streams: Map.delete(s.streams, key)}, [{:release_slot, key}]}
      %{} = x -> {:ok, put_in(s.streams[key], x), []}
      _ -> {:error, Error.new(:invalid_stream)}
    end
  end
end

defmodule Snakepit.Core.Session.Binding do
  @moduledoc "Nonblocking driver commands. Completion, bytes and failures arrive as fenced messages."
  alias Snakepit.Core.{Error, Session}
  @type accepted :: :accepted | {:error, Error.t()}
  @callback connect(pid(), %Session.Offer{}, pid()) :: accepted()
  @callback enqueue(pid(), Session.Frame.t()) :: accepted()
  @callback disconnect(pid(), binary()) :: accepted()
end

defmodule Snakepit.Core.Session.Service do
  @moduledoc """
  Async Pool to authority port. Owner and reply recipient are distinct.
  Acceptance reserves a bounded slot. Only Delivery settles the attempt.
  Confirmation is a message, never a closure. Cancellation is not cessation.
  """
  alias Snakepit.Core.{Error, Request, Session}

  @callback submit(pid(), Request.t(), owner :: pid(), reply_to :: pid()) ::
              {:ok, Session.Key.t()} | {:error, Error.t()}
  @callback control(pid(), Session.command(), sender :: pid()) :: :accepted | {:error, Error.t()}
end
