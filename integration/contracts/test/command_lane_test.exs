lane_source = Path.expand("../lib/snakepit/qualification/packages/command_lane.ex", __DIR__)
{:defmodule, _, [_, [do: lane_body]]} = Code.string_to_quoted!(File.read!(lane_source))
for name <- [Snakepit.PackagesCommandLaneHeldFixture, Snakepit.PackagesCommandLaneLostFixture] do
  Module.create(name, lane_body, Macro.Env.location(__ENV__))
end

defmodule Snakepit.PackagesCommandLaneTest do
  use ExUnit.Case, async: true

  # Every negative owns a separate module/generation. No production reset or
  # relaxed async setting can erase a lane used by another test.
  test "actual native exit and EOF do not release a slot before actual worker DOWN" do
    lane = Snakepit.PackagesCommandLaneHeldFixture
    lease = lane.reserve!(:command, %{command_id: "held-native", audit: "fixture-owned"}, now() + 30_000)
    parent = self()
    {worker, monitor} = spawn_monitor(fn -> native_owner(lane, lease, parent) end)
    assert_receive {:native_ready, ^worker, pid}, 5000
    assert is_integer(pid) and pid > 0
    send(worker, :native_release)
    assert_receive {:native_completed, ^worker, ^pid}, 5000
    query = make_ref()
    send(lease.owner, {:"$gen_call", {self(), query}, {{:join, self()}, lease}})
    state = :sys.get_state(lease.owner)
    assert state.jobs[lease.token].waiter == {self(), query}
    refute state.jobs[lease.token].down
    assert lane.snapshot().outstanding == 1
    refute_receive {^query, :ok}, 0
    send(worker, :owner_release)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 5000
    assert_receive {^query, :ok}, 5000
    assert lane.snapshot().outstanding == 0
    refute lane.snapshot().fenced
  end

  test "actual caller and generation loss cannot create a fresh native lane" do
    lane = Snakepit.PackagesCommandLaneLostFixture
    parent = self()
    {caller, caller_monitor} = spawn_monitor(fn ->
      lease = lane.reserve!(:command, %{command_id: "original-native", audit: "fixture-owned"}, now() + 30_000)
      worker = spawn(fn -> native_owner(lane, lease, parent) end)
      send(parent, {:original, lease, worker})
      receive do :done -> :ok after 30_000 -> raise "fixture caller watchdog" end
    end)
    assert_receive {:original, lease, worker}, 5000
    worker_monitor = Process.monitor(worker)
    assert_receive {:native_ready, ^worker, pid}, 5000
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^caller_monitor, :process, ^caller, :killed}, 5000
    assert :refused == fresh_admission(lane)
    assert lane.snapshot().fenced
    assert [%{original_os_pid: ^pid}] = lane.snapshot().obligations
    send(worker, :native_release)
    assert_receive {:native_completed, ^worker, ^pid}, 5000
    lane_monitor = Process.monitor(lease.owner)
    Process.exit(lease.owner, :kill)
    assert_receive {:DOWN, ^lane_monitor, :process, _, :killed}, 5000
    assert :refused == fresh_admission(lane)
    # The source fixture observes the original native process's exit/EOF and
    # then this actual worker DOWN; the lost lane itself remains fenced.
    send(worker, :owner_release)
    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, :normal}, 5000
    assert lane.snapshot().fenced
  end

  defp fresh_admission(lane) do
    task = Task.async(fn ->
      try do
        lane.reserve!(:command, %{command_id: "replacement", audit: "fixture-owned"}, now() + 5000)
        :unexpected_admission
      rescue
        ArgumentError -> :refused
      end
    end)
    Task.await(task, 5000)
  end

  defp native_owner(lane, lease, parent) do
    Process.flag(:trap_exit, true)
    :ok = lane.register!(lease)
    python = System.find_executable(if(match?({:win32, _}, :os.type()), do: "python.exe", else: "python3.13")) ||
      raise "actual Python3.13 required for the native owner barrier"
    program = "import sys; assert sys.version_info >= (3,13); print('ready', flush=True); assert sys.stdin.buffer.read(1) == bytes([1])"
    platform = if match?({:win32, _}, :os.type()), do: [:overlapped_io], else: []
    port = Port.open({:spawn_executable, String.to_charlist(python)}, platform ++
      [:binary, :use_stdio, :exit_status, :eof, :hide, {:line, 64},
        {:args, Enum.map(["-I", "-B", "-c", program], &String.to_charlist/1)}])
    {:os_pid, pid} = Port.info(port, :os_pid)
    lane.acquired(lease, pid)
    try do
      receive do {^port, {:data, {:eol, line}}} -> true = String.trim(line) == "ready"
      after 5000 -> raise "native entered barrier missing" end
      send(parent, {:native_ready, self(), pid})
      receive do :native_release -> true = Port.command(port, <<1>>, [:nosuspend])
      after 10_000 -> raise "native release barrier missing" end
      native_exit(port, nil, false, now() + 5000)
      lane.completed(lease, true, %{original_os_pid: pid, root_exit_observed: true, output_complete: true})
      send(parent, {:native_completed, self(), pid})
      receive do :owner_release -> :ok after 10_000 -> raise "owner release barrier missing" end
    after
      try do Port.close(port) rescue ArgumentError -> :ok end
    end
  end

  defp native_exit(_port, 0, true, _ending), do: :ok
  defp native_exit(port, code, eof, ending) do
    receive do
      {^port, {:exit_status, status}} -> native_exit(port, status, eof, ending)
      {^port, :eof} -> native_exit(port, code, true, ending)
      {:EXIT, ^port, :normal} -> native_exit(port, code, eof, ending)
      other -> raise "unexpected original native evidence #{inspect(other)}"
    after max(ending - now(), 0) -> raise "native exit/EOF join missing" end
  end
  defp now, do: System.monotonic_time(:millisecond)
end
