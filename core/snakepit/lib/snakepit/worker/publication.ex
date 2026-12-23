defmodule Snakepit.Worker.Publication do
  @moduledoc "A local resource handoff. Only the owning caller can confirm the endpoint token."
  @enforce_keys [:endpoint, :token, :owner, :result, :failure, :deadline]
  defstruct @enforce_keys

  def accept(%__MODULE__{owner: owner} = delivery) when owner == self() do
    case GenServer.call(
           delivery.endpoint,
           {:confirm_publication, delivery.token},
           max(0, delivery.deadline - System.monotonic_time(:millisecond))
         ) do
      :ok -> delivery.result
      _ -> delivery.failure
    end
  catch
    :exit, _ -> delivery.failure
  end

  def accept(result), do: result
end
