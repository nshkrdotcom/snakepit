defmodule Snakepit.Core.Placement do
  @moduledoc """
  Pure forwarding and settlement for a future authenticated authority hop.
  Construct only for remote placement. Local calls allocate no envelope.
  The host supplies authenticated membership and elapsed monotonic durations.
  """
  alias Snakepit.Core.{Contract, Error, Outcome, Request, Target}
  @enforce_keys [:target, :authority_epoch, :request]
  defstruct [:target, :authority_epoch, :request, :delegation_ref, hops_left: 4]

  def forward(
        %__MODULE__{request: %Request{} = request, hops_left: hops} = envelope,
        member,
        elapsed_ms
      )
      when is_integer(hops) and hops in 1..4 and is_integer(elapsed_ms) and elapsed_ms >= 0 do
    with :ok <- Target.validate(envelope.target),
         true <- is_nil(envelope.delegation_ref) or Contract.id?(envelope.delegation_ref),
         :ok <- Request.ingress(request),
         true <- authorized?(envelope, member),
         true <- elapsed_ms < request.budget_ms do
      {:ok,
       %{
         envelope
         | hops_left: hops - 1,
           request: %{request | budget_ms: request.budget_ms - elapsed_ms}
       }}
    else
      false -> {:error, Error.new(:placement_rejected)}
      error -> error
    end
  end

  def forward(_, _, _), do: {:error, Error.new(:invalid_placement)}

  @doc "After possible dispatch, invalid or lost evidence cannot prove rejection."
  def settle(%__MODULE__{} = envelope, member, outcome) do
    if authorized?(envelope, member) and Outcome.valid_for?(outcome, envelope.request),
      do: Snakepit.Core.Settlement.resolve(envelope.request, {:ok, outcome}),
      else: Outcome.unknown(envelope.request, :authority_settlement_unknown)
  end

  defp authorized?(
         %{target: %Target{node: node, authority_id: id}, authority_epoch: epoch},
         %{node: node, authority_id: id, authority_epoch: epoch}
       ),
       do: Contract.id?(node) and Contract.id?(id) and Contract.id?(epoch)

  defp authorized?(_, _), do: false

  # Destination ingress authenticates the session and reattests any delegation.
  # Membership or a forwarding reference alone can never supply the principal.
  def attest(%__MODULE__{}, _authenticated_session), do: Error.deferred("remote_principal")
  def dispatch(%__MODULE__{}), do: Error.deferred("distributed_authority")
end
