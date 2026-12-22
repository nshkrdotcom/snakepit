defmodule Snakepit.Worker.Custodian do
  @moduledoc "Endpoint side of the owned-session protocol. Recovery lives in the managed project."
  def launch_proof(server), do: GenServer.call(server, :launch_proof)

  def attach(server, endpoint, identity),
    do: GenServer.call(server, {:attach, endpoint, identity})

  def retire(server, reason), do: GenServer.call(server, {:retire, reason})
end
