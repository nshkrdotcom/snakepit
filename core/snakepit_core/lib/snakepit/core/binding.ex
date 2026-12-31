defmodule Snakepit.Core.Binding do
  @moduledoc """
  One serial protocol4 conversation per admitted authority.
  Communication effects. A binding drives its protocol from explicit byte,
  time, demand and loss events. Only the driver owns I/O and timers. Protocol
  transitions never invoke guest code, grant admission or release capacity.
  A driver must retain its session fence across asynchronous completions.
  Failures say whether execution may have been dispatched.

  `connect/1` uses a finite configured readiness budget and returns only after
  peer identity/capabilities are established. OS launch receipt is not guest
  readiness. Retrying connection establishment or a protocol-defined idempotent
  Hello does not authorize retrying `execute/2`.
  """
  alias Snakepit.Core.{Error, Outcome, Request}

  @type hello :: %{
          required(:worker_id) => binary(),
          required(:incarnation_id) => binary(),
          required(:capabilities) => map(),
          optional(:session_id) => binary(),
          optional(:binding_ref) => term(),
          optional(:event_source) => pid(),
          optional(:protocol_version) => pos_integer(),
          optional(:fence) => map(),
          optional(:original_identity) => map()
        }
  # A session-bearing binding sends {:snakepit_binding_event, binding_ref,
  # {:session_lost, fence}} to its connecting owner. This is not cessation evidence.
  @callback connect(map() | keyword()) :: {:ok, term(), hello()} | {:error, Error.t()}
  @callback execute(term(), Request.t()) ::
              Outcome.t()
              | {:error, :not_dispatched | :possibly_dispatched, Error.t()}
  @callback disconnect(term()) :: :ok | {:error, Error.t()}
  # Abandonment must not advertise a voluntary quiescent close. Session-bearing
  # implementations must retain unsafe-incarnation evidence at the peer.
  @callback abandon(term()) :: :ok | {:error, Error.t()}
  @doc "Authenticate possession of the credential provisioned only to this owned launch."
  @callback connect_owned(map() | keyword(), binary()) ::
              {:ok, term(), hello()} | {:error, Error.t()}
  @optional_callbacks abandon: 1, connect_owned: 2
end
