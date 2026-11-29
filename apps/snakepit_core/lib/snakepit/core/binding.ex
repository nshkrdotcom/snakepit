defmodule Snakepit.Core.Binding do
  @moduledoc """
  Communication effects. Failures say whether execution may have been dispatched.

  `connect/1` uses a finite configured readiness budget and returns only after
  peer identity/capabilities are established. OS launch receipt is not guest
  readiness. Retrying connection establishment or a protocol-defined idempotent
  Hello does not authorize retrying `execute/2`.
  """
  alias Snakepit.Core.{Error, Outcome, Request}
  @type hello :: %{worker_id: binary(), incarnation_id: binary(), capabilities: map()}
  @callback connect(map() | keyword()) :: {:ok, term(), hello()} | {:error, Error.t()}
  @callback execute(term(), Request.t()) ::
              Outcome.t()
              | {:error, :not_dispatched | :possibly_dispatched, Error.t()}
  @callback disconnect(term()) :: :ok | {:error, Error.t()}
end
