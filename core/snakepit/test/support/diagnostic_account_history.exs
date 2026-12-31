defmodule Snakepit.Test.DiagnosticAccountHistory do
  @moduledoc false
  import ExUnit.Assertions
  alias Snakepit.Worker.Observation

  def run do
    controller = self()
    Process.put(:diagnostic_owners, [])
    try do
      for index <- 1..64 do
        parent = spawn(fn ->
          observation = Observation.open(fn _, _, _ ->
            send(controller, {:diagnostic_entered, self(), index})
            receive do :release_diagnostic -> :ok end
          end)
          send(controller, {:diagnostic_reserved, self(), observation})
          Observation.emit(observation, [:snakepit, :endpoint, :settlement], %{}, %{status: :pending})
          receive do :release_parent -> :ok end
        end)
        assert_receive {:diagnostic_reserved, ^parent, observation}
        assert observation != nil
        Process.put(:diagnostic_owners, [{parent, observation} | Process.get(:diagnostic_owners)])
        assert_receive {:diagnostic_entered, worker, ^index}
        assert worker == observation.owner
        monitor = Process.monitor(parent)
        Process.exit(parent, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^parent, :killed}
        assert Process.alive?(worker)
      end
      assert nil == Observation.open(fn _, _, _ -> flunk("capacity replacement") end)
      assert length(:ets.tab2list(:snakepit_diagnostic_obligations)) == 64
      assert Enum.all?(Process.get(:diagnostic_owners), fn {_, observation} ->
        Process.alive?(observation.owner) and Observation.pending?(observation)
      end)
      # The accounting owner may restart, but its VM-heir table retains every
      # live original worker, including those whose shell already terminated.
      account = Process.whereis(:snakepit_diagnostic_account)
      monitor = Process.monitor(account)
      Process.exit(account, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^account, :killed}
      assert nil == Observation.open(fn _, _, _ -> flunk("account restart replacement") end)
    after
      for {parent, observation} <- Process.delete(:diagnostic_owners) do
        send(parent, :release_parent)
        send(observation.owner, :release_diagnostic)
        assert :ok = Observation.close(observation)
      end
    end
    :ok
  end
end
