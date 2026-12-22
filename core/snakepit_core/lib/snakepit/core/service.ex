defmodule Snakepit.Core.Service do
  @moduledoc """
  Serial profile only. Concurrent sessions use Snakepit.Core.Session ports and delivery tokens.
  Effect-local service port implemented by worker endpoints and poolers.

  A service-backed Executor resolves a portable Target to `{service_module, local_handle}`.
  The handle may be a PID or registry reference inside that implementation;
  it is never inserted into portable core data or transmitted to a guest.
  """
  alias Snakepit.Core.{Error, Handle, Outcome, Request, Scope}
  @type local_handle :: term()
  @callback invoke(local_handle(), Request.t(), keyword()) :: Outcome.t()
  @callback open_scope(local_handle(), binary(), keyword()) ::
              {:ok, Scope.t()} | {:error, Error.t()}
  @callback close_scope(local_handle(), Scope.t(), keyword()) :: Outcome.t()
  @callback release(local_handle(), Scope.t(), [Handle.t()], keyword()) :: Outcome.t()
  @callback describe(local_handle()) :: {:ok, Snakepit.Core.Eligibility.t()} | {:error, Error.t()}
  @callback subscribe(local_handle(), pid()) ::
              {:ok, reference(), pid(), Snakepit.Core.Eligibility.t()} | {:error, Error.t()}
  @callback unsubscribe(local_handle(), reference()) :: :ok
  @optional_callbacks describe: 1, subscribe: 2, unsubscribe: 2
end
