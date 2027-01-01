defmodule Snakepit.Worker.Custodian do
  @moduledoc "Endpoint side of the owned-session protocol. Recovery lives in the managed project."
  def launch_proof(server), do: GenServer.call(server, :launch_proof)

  def attach(server, endpoint, identity),
    do: GenServer.call(server, {:attach, endpoint, identity})

  def retire(server, reason), do: GenServer.call(server, {:retire, reason})

  @doc false
  def request(server, message) do
    case GenServer.whereis(server) do
      pid when is_pid(pid) and node(pid) == node() ->
        ref = :erlang.monitor(:process, pid, [{:alias, :demonitor}])
        send(pid, {:"$gen_call", {self(), [:alias | ref]}, message})
        {:ok, %{pid: pid, ref: ref}}

      _ ->
        {:error, :custodian_unavailable}
    end
  end
end
