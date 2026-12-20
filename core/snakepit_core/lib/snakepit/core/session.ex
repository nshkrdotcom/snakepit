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
    @enforce_keys [:id, :max_in_flight, :max_pending_bytes, :affinity, :on_cancel]
    defstruct @enforce_keys
  end

  defmodule Offer do
    @enforce_keys [:epoch, :release_id, :lanes, :codecs, :representations,
      :max_frame_bytes, :max_pending_bytes, :max_items, :control_bytes]
    defstruct @enforce_keys ++ [initiators: [:host], attachments: []]
  end

  defmodule Selection do
    @enforce_keys [:epoch, :release_id, :codec, :representations, :lanes,
      :max_frame_bytes, :max_pending_bytes, :max_items, :control_bytes,
      :initiators, :attachments]
    defstruct @enforce_keys
  end

  defmodule Key do
    @enforce_keys [:epoch, :initiator, :stream_id]
    defstruct @enforce_keys
    @type t :: %__MODULE__{epoch: binary(), initiator: :host | :guest, stream_id: pos_integer()}
  end

  defmodule Frame do
    @enforce_keys [:epoch, :initiator, :stream_id, :sequence, :kind]
    defstruct @enforce_keys ++ [:lane, :attempt_id, :payload, :attachment, items: 0, bytes: 0]
    @type kind :: :hello | :accept | :open | :data | :attachment | :gap | :credit |
      :cancel | :cancel_ack | :terminal | :quiescent | :release | :lease | :revoke | :close
    @type t :: %__MODULE__{kind: kind()}
  end

  defmodule Delivery do
    @moduledoc "Single-use handoff scoped to live owner and attempt. Never a guest frame."
    @enforce_keys [:key, :attempt_id, :owner, :token, :outcome]
    defstruct @enforce_keys
  end

  @type command :: {:credit, Key.t(), pos_integer(), pos_integer()} |
    {:cancel, Key.t()} | {:confirm, Key.t(), binary()} | {:release, Key.t(), binary()}
  @type event :: {:opened, Key.t(), binary(), binary()} | {:received, Frame.t()} | {:written, Key.t(), non_neg_integer()} |
    {:expired, Key.t()} | {:owner_down, Key.t()} | {:control, command()} | :lost
  @type effect :: {:send, Frame.t()} | {:deliver, struct()} | {:release_slot, Key.t()} |
    {:isolate, Key.t() | :session} | {:settle_unknown, Key.t()}

  @spec negotiate(%Offer{}, %Offer{}) :: {:ok, %Selection{}} | {:error, Error.t()}
  def negotiate(_approved, _peer), do: Error.deferred("session.negotiate")
  @spec start(%Selection{}) :: {:ok, map()} | {:error, Error.t()}
  def start(_selection), do: Error.deferred("session.start")
  @spec step(map(), event()) :: {:ok, map(), [effect()]} | {:error, Error.t()}
  def step(_state, _event), do: Error.deferred("session.step")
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
