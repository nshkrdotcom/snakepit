defmodule Snakepit.Core.Binding do
  @moduledoc """
  Communication effects. Failures say whether execution may have been dispatched.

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
          optional(:protocol_version) => pos_integer()
        }
  # A session-bearing binding sends {:snakepit_binding_event, binding_ref,
  # {:session_lost, fence}} to its connecting owner. This is not cessation evidence.
  @callback connect(map() | keyword()) :: {:ok, term(), hello()} | {:error, Error.t()}
  @callback execute(term(), Request.t()) ::
              Outcome.t()
              | {:error, :not_dispatched | :possibly_dispatched, Error.t()}
  @callback disconnect(term()) :: :ok | {:error, Error.t()}
end
