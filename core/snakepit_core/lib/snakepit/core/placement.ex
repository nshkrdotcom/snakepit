defmodule Snakepit.Core.Placement do
  @moduledoc """
  Portable forwarding contract for a future authority router. Node labels are
  data. Only the local host resolves membership, measures elapsed time and
  chooses a connection. No automatic retries after forwarding.
  """
  alias Snakepit.Core.{Contract, Error, Request, Target}
  @enforce_keys [:target, :authority_epoch, :request]
  defstruct [:target, :authority_epoch, :request]

  def forward(%__MODULE__{request: %Request{} = request} = envelope, epoch, elapsed_ms)
      when is_integer(elapsed_ms) and elapsed_ms >= 0 do
    with :ok <- Target.validate(envelope.target),
         :ok <- Request.validate(request),
         true <- Contract.id?(epoch) and envelope.authority_epoch == epoch,
         true <- elapsed_ms < request.budget_ms do
      {:ok, %{envelope | request: %{request | budget_ms: request.budget_ms - elapsed_ms}}}
    else
      false -> {:error, Error.new(:placement_rejected)}
      error -> error
    end
  end

  def forward(_, _, _), do: {:error, Error.new(:invalid_placement)}
  def dispatch(%__MODULE__{}), do: Error.deferred("distributed_authority")
end
