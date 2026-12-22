defmodule Snakepit.Core.Executor do
  @moduledoc """
  Execute an operation against an explicit target. Only invoke/3 is required.
  The host supplies the selected executor’s exported name/arity pairs. Callback presence is a structural check.
  Each backend must admit requirements against its own trusted facts before effects.
  Resource and eligibility protocols are optional groups.
  Core declares the contract and performs no effects or target lookup.

  Invocation, release and close settle with a matching Outcome. Opening a scope
  publishes `{:ok, scope}` only after confirmed creation. A lost or invalid
  settlement returns `:scope_open_unknown`, never an unconfirmed descriptor;
  its error details retain request, attempt and trace IDs when allocated.

  Generated requests contain Invocation. The authority resolves Catalog.prepare,
  authorizes the exact dispatch and calls Settlement.assess with the selected
  Definition before publication or reuse, including for invoke-only execution.
  Never accept caller definitions, validators or principals in per-call options.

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
  @optional_callbacks open_scope: 3, close_scope: 3, release: 4,
                      describe: 2, subscribe: 3, unsubscribe: 3

  @doc "Check structural support after validating the bounded request. The backend still owns admission."
  def admit_shape(exports, %Request{scope: nil, operation: op}) do
    cond do
      match?(%Snakepit.Core.Operation{namespace: "snakepit.resource"}, op) -> check(exports, :resources)
      contains_handle?(Request.input(op)) -> {:error, Error.new(:scope_required)}
      true -> :ok
    end
  end
  def admit_shape(exports, %Request{}), do: check(exports, :resources)

  defp contains_handle?(%Handle{}), do: true
  defp contains_handle?(%Snakepit.Core.Value.Extension{value: value}), do: contains_handle?(value)
  defp contains_handle?(list) when is_list(list), do: Enum.any?(list, &contains_handle?/1)
  defp contains_handle?(map) when is_map(map) and not is_struct(map),
    do: Enum.any?(map, fn {_, value} -> contains_handle?(value) end)
  defp contains_handle?(_), do: false

  def check(exports, group) do
    callbacks = case group do
      :invoke -> [invoke: 3]
      :resources -> [open_scope: 3, close_scope: 3, release: 4]
      :eligibility -> [describe: 2, subscribe: 3, unsubscribe: 3]
    end

    if is_list(exports) and Enum.all?(callbacks, &(&1 in exports)),
      do: :ok, else: {:error, Error.new(if(group == :invoke, do: :invalid_executor, else: :unsupported_capability),
                                        "", %{"group" => Atom.to_string(group)})}
  end
end
