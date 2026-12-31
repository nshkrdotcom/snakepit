defmodule Snakepit.Test.CarrierAccountHistory do
  @moduledoc false
  import ExUnit.Assertions
  alias Snakepit.Carrier.Owner
  alias Snakepit.Worker.Guest

  defmodule Carrier do
    @behaviour Snakepit.Carrier
    def valid_spec?(observer), do: is_pid(observer)
    def open(observer, context) do
      send(observer, {:carrier_open_entered, self(), context.deadline})
      receive do :release_open -> :ok end
      {:ok, %{observer: observer}, {:inherited_bootstrap, %{}}}
    end
    def bind(_, _), do: raise("a dead Guest cannot bind")
    def send_frame(_, _), do: raise("a dead Guest cannot send")
    def handle_info(_, _), do: :unmatched
    def close(state) do
      send(state.observer, {:carrier_close_entered, self()})
      receive do :release_close -> :ok end
    end
  end

  defmodule NoAcquisition do
    @behaviour Snakepit.Custody
    def begin(profile, _, _, _) do
      send(profile.observer, :unexpected_acquisition)
      raise "blocked or retired preparation cannot acquire custody"
    end
    def command(_, _, _, _, _), do: raise("no custody was acquired")
    def message(_, _), do: :unmatched
    def terminate(_), do: :ok
  end

  def run do
    controller = self()
    Process.put(:carrier_owners, [])
    try do
      for index <- 1..64 do
        profile = Snakepit.Test.GuestFixture.profile(%{
          id: "orphan-carrier-#{index}", observer: controller,
          channel: {:carrier, Carrier, controller}, containment: :group,
          ttl: nil, catalog: nil, digest: String.duplicate("a", 64),
          release: String.duplicate("b", 64)})
        parent = spawn(fn ->
          {:ok, guest} = Guest.start_link(profile, NoAcquisition)
          send(controller, {:guest_started, self(), guest})
          receive do :release_parent -> :ok end
        end)
        assert_receive {:guest_started, ^parent, guest}, 2000
        assert_receive {:carrier_open_entered, owner, original_end}, 2000
        assert is_integer(original_end)
        assert {:error, %{code: :unavailable}} = Guest.context(guest)
        shell = :sys.get_state(guest)
        assert shell.state.startup_deadline == original_end
        assert elem(shell.carrier, 1).owner == owner
        worker_monitor = Process.monitor(owner)
        Process.put(:carrier_owners, [{parent, guest, owner, worker_monitor} |
          Process.get(:carrier_owners)])
        parent_monitor = Process.monitor(parent)
        guest_monitor = Process.monitor(guest)
        Process.exit(parent, :kill)
        assert_receive {:DOWN, ^parent_monitor, :process, ^parent, :killed}
        assert_receive {:DOWN, ^guest_monitor, :process, ^guest, :killed}
        assert Process.alive?(owner)
      end

      context = %{deadline: System.monotonic_time(:millisecond) + 10_000}
      assert {:error, :carrier_capacity} = Owner.start({:carrier, Carrier, controller}, context, make_ref())
      assert length(:ets.tab2list(:snakepit_carrier_obligations)) == 64
      account = Process.whereis(:snakepit_carrier_account)
      account_monitor = Process.monitor(account)
      Process.exit(account, :kill)
      assert_receive {:DOWN, ^account_monitor, :process, ^account, :killed}
      assert {:error, :carrier_capacity} = Owner.start({:carrier, Carrier, controller}, context, make_ref())
      refute_received :unexpected_acquisition

      for {_, _, owner, _} <- Process.get(:carrier_owners), do: send(owner, :release_open)
      for {_, _, owner, monitor} <- Process.get(:carrier_owners) do
        assert_receive {:carrier_close_entered, ^owner}, 2000
        assert Process.alive?(owner)
        refute_received {:DOWN, ^monitor, :process, ^owner, _}
      end
      # Returning from open and receiving the original parent's DOWN are not
      # close completion. Every original actor is still charged while closing.
      assert {:error, :carrier_capacity} = Owner.start({:carrier, Carrier, controller}, context, make_ref())
      refute_received :unexpected_acquisition
      for {_, _, owner, _} <- Process.get(:carrier_owners), do: send(owner, :release_close)
      for {_, _, owner, monitor} <- Process.get(:carrier_owners) do
        assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}, 2000
      end
    after
      for {parent, guest, owner, _} <- Process.delete(:carrier_owners) do
        Process.exit(parent, :kill)
        Process.exit(guest, :kill)
        monitor = Process.monitor(owner)
        send(owner, :release_open)
        send(owner, :release_close)
        assert_receive {:DOWN, ^monitor, :process, ^owner, _}, 2000
      end
    end
    :ok
  end
end
