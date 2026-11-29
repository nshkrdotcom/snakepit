defmodule Snakepit.Core.Executor do
  @moduledoc """
  Portable effect boundary implemented by a composition's authority resolver.
  Core declares the contract and performs no effects or target lookup.

  Invocation, release and close settle with a matching Outcome. Opening a scope
  publishes `{:ok, scope}` only after confirmed creation. A lost or invalid
  settlement returns `:scope_open_unknown`, never an unconfirmed descriptor;
  its error details retain request, attempt and trace IDs when allocated.

  Resource options carry `:budget_ms`, `:trace`, `:request_id` and `:attempt_id`.
  Omitted IDs are allocated once by the effect shell. Trusted local `:caller`
  metadata preserves the original owner across forwarding tasks; it is not
  portable data, authorization against same-VM code, or a serialized PID.
  """
  alias Snakepit.Core.{Error, Handle, Outcome, Request, Scope, Target}
  @callback invoke(Target.t(), Request.t(), keyword()) :: Outcome.t()
  @callback open_scope(Target.t(), binary(), keyword()) :: {:ok, Scope.t()} | {:error, Error.t()}
  @callback close_scope(Target.t(), Scope.t(), keyword()) :: Outcome.t()
  @callback release(Target.t(), Scope.t(), [Handle.t()], keyword()) :: Outcome.t()
  @callback describe(Target.t(), keyword()) ::
              {:ok, Snakepit.Core.Eligibility.t()} | {:error, Error.t()}
  @callback subscribe(Target.t(), pid(), keyword()) ::
              {:ok, reference(), pid(), Snakepit.Core.Eligibility.t()} | {:error, Error.t()}
  @callback unsubscribe(Target.t(), reference(), keyword()) :: :ok
  @optional_callbacks describe: 2, subscribe: 3, unsubscribe: 3
end
