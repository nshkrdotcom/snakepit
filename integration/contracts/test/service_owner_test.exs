for {file, replacements} <- [
      {"service_capacity.ex", [{"Snakepit.Qualification.ServiceCapacity", "Snakepit.Qualification.ServiceOwnerTest.IsolatedCapacity"}]},
      {"service_owner.ex", [{"Snakepit.Qualification.ServiceOwner", "Snakepit.Qualification.ServiceOwnerTest.IsolatedOwner"},
        {"Snakepit.Qualification.ServiceCapacity", "Snakepit.Qualification.ServiceOwnerTest.IsolatedCapacity"}]}
    ] do
  source = Path.expand("../lib/snakepit/qualification/" <> file, __DIR__)
  bytes = File.read!(source)
  isolated = Enum.reduce(replacements, bytes, fn {original, replacement}, acc ->
    String.replace(acc, original, replacement)
  end)
  Code.compile_string(isolated, source)
end

defmodule Snakepit.Qualification.ServiceOwnerTest do
  use ExUnit.Case, async: true
  alias __MODULE__.IsolatedCapacity, as: ServiceCapacity
  alias __MODULE__.IsolatedOwner, as: ServiceOwner

  defp fixture!(barrier_port \\ nil) do
    executable = System.find_executable(if(match?({:win32, _}, :os.type()), do: "python.exe", else: "python3.13")) ||
      flunk("actual Python3.13 required for the native I/O owner witness")
    directory = Path.join(System.tmp_dir!(), "pit-service-owner-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower))
    File.mkdir!(directory)
    code = if is_nil(barrier_port) do
      "import sys; assert sys.version_info >= (3,13); sys.stdout.buffer.write(b'AB'); sys.stdout.buffer.flush(); assert sys.stdin.buffer.read(1) == b'E'"
    else
      "import sys,socket; assert sys.version_info >= (3,13); s=socket.create_connection(('127.0.0.1',int(sys.argv[1])),3); s.settimeout(30); sys.stdout.buffer.write(b'AB'); sys.stdout.buffer.flush(); assert s.recv(1) == b'E'; s.close()"
    end
    args = ["-I", "-B", "-c", code] ++ if(barrier_port, do: [Integer.to_string(barrier_port)], else: [])
    {ServiceOwner.start!(executable, args, directory, [], 3000, 5000), directory}
  end

  test "the selected copied environment runs as the original service process" do
    alias Snakepit.Qualification.Packages.{CommandLane, NativeScope}
    python = System.find_executable(if(match?({:win32, _}, :os.type()), do: "python.exe", else: "python3.13")) ||
      flunk("actual Python3.13 is required for the native service identity witness")
    root = Path.join(System.tmp_dir!(), "pit-service-image-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower))
    File.mkdir!(root)
    on_exit(fn ->
      # An unsuccessful fixture keeps the actual original audit and objects.
      # Neither test failure nor directory removal supplies their retirement.
      if CommandLane.snapshot().outstanding == 0 and ServiceCapacity.report()["charged"] == 0,
        do: File.rm_rf!(root)
    end)
    venv = Path.join(root, "venv")
    helper = Path.expand("../qualification/packages/fixtures/native_scope.py", __DIR__)
    {_, preparation} = NativeScope.run!(python, ["-m", "venv", "--without-pip", "--copies", venv],
      root, [], Path.join(root, "commands"), python, helper, 30_000)
    assert NativeScope.succeeded?(preparation)
    interpreter = Path.join(venv, if(match?({:win32, _}, :os.type()), do: "Scripts/python.exe", else: "bin/python"))
    assert File.lstat!(interpreter).type == :regular
    directory = Path.join(root, "service"); File.mkdir!(directory)
    code = "import os,sys; assert sys.version_info >= (3,13); assert sys.prefix != sys.base_prefix; sys.stdout.buffer.write(os.getpid().to_bytes(8,'big')+b'V'); sys.stdout.buffer.flush(); assert sys.stdin.buffer.read(1)==b'E'"
    owner = ServiceOwner.start!(interpreter, ["-I", "-B", "-c", code], directory, [], 5000, 10_000)
    assert <<actual_pid::unsigned-big-64, ?V>> = ServiceOwner.read!(owner, 9, owner.deadline)
    assert actual_pid == owner.pid
    assert :ok == ServiceOwner.finish!(owner)
    assert :retired == ServiceOwner.cleanup(owner)
    record = Path.join(owner.audit, "final.json") |> File.read!() |> JSON.decode!()
    assert record["executable"]["path"] == interpreter
    assert record["executable_identity_verified"]
    if match?({:win32, _}, :os.type()) do
      assert record["python_image"]["pyvenv_cfg"] != nil
      assert record["native_executable"]["path"] == record["python_image"]["path"]
      assert record["native_executable"]["sha256"] == record["python_image"]["sha256"]
    end
  end

  test "VM generation retains the original root across timeout and caller loss until exact native retirement" do
    # Complete one real positive owner before the deliberately unresolved cut.
    {owner, directory} = fixture!()
    assert is_integer(owner.pid) and owner.pid > 0
    assert "AB" == ServiceOwner.read!(owner, 2, owner.deadline)
    assert ServiceOwner.pending?(owner)
    assert :ok == ServiceOwner.finish!(owner)
    assert :retired == ServiceOwner.cleanup(owner)
    record = Path.join(owner.audit, "final.json") |> File.read!() |> JSON.decode!()
    assert record["os_pid"] == owner.pid
    assert record["root_exit_observed"] and record["output_complete"] and record["exit"] == 0
    assert File.regular?(Path.join(owner.audit, "owner-down.json"))
    File.rm_rf!(directory)

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: false, backlog: 1])
    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)
    observer = self()
    {caller, caller_down} = spawn_monitor(fn ->
      {original, _retained} = fixture!(port)
      assert "AB" == ServiceOwner.read!(original, 2, original.deadline)
      send(observer, {:original_owner, original})
      receive do :expire -> :ok end
      assert_raise ArgumentError, fn ->
        ServiceOwner.read!(original, 1, System.monotonic_time(:millisecond) + 20)
      end
      send(observer, {:original_expired, original.audit})
      receive do :leave -> :ok end
    end)
    {:ok, peer} = :gen_tcp.accept(listener, 3000)
    :gen_tcp.close(listener)
    on_exit(fn ->
      :gen_tcp.send(peer, "E")
      :gen_tcp.close(peer)
      send(caller, :expire)
      send(caller, :leave)
    end)
    assert_receive {:original_owner, original}, 1000
    worker_down = Process.monitor(original.owner)
    # Queue another row's actual retirement ahead of the unresolved update.
    # The synchronous claim flag must still prevent refresh from reopening
    # admission while that unresolved message remains pending in the mailbox.
    other = Task.async(fn ->
      {second, second_directory} = fixture!()
      assert "AB" == ServiceOwner.read!(second, 2, second.deadline)
      send(observer, {:second_original_owner, second})
      receive do :finish -> :ok end
      result = ServiceOwner.finish!(second)
      File.rm_rf!(second_directory)
      result
    end)
    assert_receive {:second_original_owner, second}, 1000
    capacity = original.capacity.owner
    :ok = :sys.suspend(capacity)
    on_exit(fn ->
      send(other.pid, :finish)
      try do :sys.resume(capacity) catch _, _ -> :ok end
    end)
    second_down = Process.monitor(second.owner)
    send(other.pid, :finish)
    assert_receive {:DOWN, ^second_down, :process, second_worker, :normal}, 1000
    assert second_worker == second.owner
    send(caller, :expire)
    assert_receive {:original_expired, audit}, 1000
    :ok = :sys.resume(capacity)
    assert Task.await(other, 1000) == :ok
    assert %{ "state" => "unresolved", "capacity" => 4, "charged" => 1 } = ServiceCapacity.report()
    assert Process.alive?(original.owner)
    assert_raise ArgumentError, fn -> ServiceOwner.ensure_capacity!() end
    send(caller, :leave)
    assert_receive {:DOWN, ^caller_down, :process, ^caller, :normal}, 1000
    independent = Task.async(fn ->
      try do ServiceOwner.ensure_capacity!(); :unexpected_admission
      rescue ArgumentError -> :original_owner_retained end
    end)
    assert Task.await(independent) == :original_owner_retained
    assert Process.alive?(original.owner)
    acquisition = Path.join(audit, "acquired.json") |> File.read!() |> JSON.decode!()
    assert acquisition["os_pid"] == original.pid
    refute File.exists?(Path.join(audit, "owner-down.json"))

    # This private fixture barrier causes the same original process to exit.
    # A reusable PID, elapsed time, or a killed BEAM owner supplies no proof.
    ticket = original.capacity.ticket
    :erlang.trace(capacity, true, [:send, {:tracer, self()}])
    assert :ok = :gen_tcp.send(peer, "E")
    assert_receive {:DOWN, ^worker_down, :process, original_worker, :normal}, 3000
    assert original_worker == original.owner
    assert_receive {:trace, ^capacity, :send, {^ticket, :capacity_retired}, ^caller}, 1000
    :erlang.trace(capacity, false, [:send])
    assert %{"state" => "clear", "charged" => 0} = ServiceCapacity.report()
    assert :ok = ServiceOwner.ensure_capacity!()
    final = Path.join(audit, "final.json") |> File.read!() |> JSON.decode!()
    assert final["root_exit_observed"] and final["output_complete"]
    refute final["state"] == "retired"
    assert File.regular?(Path.join(audit, "failure.json"))
    dead_caller_before_queued_down()
  end

  defp dead_caller_before_queued_down do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: false, backlog: 1])
    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)
    observer = self()
    {caller, caller_down} = spawn_monitor(fn ->
      {original, _retained} = fixture!(port)
      assert "AB" == ServiceOwner.read!(original, 2, original.deadline)
      send(observer, {:live_original, original})
      receive do :leave -> :ok end
    end)
    {:ok, peer} = :gen_tcp.accept(listener, 3000)
    :gen_tcp.close(listener)
    assert_receive {:live_original, original}, 1000
    capacity = original.capacity.owner
    ticket = original.capacity.ticket
    down = Process.monitor(original.owner)
    :ok = :sys.suspend(capacity)
    assert :erlang.suspend_process(original.owner)
    on_exit(fn ->
      try do :erlang.resume_process(original.owner) catch _, _ -> :ok end
      try do :sys.resume(capacity) catch _, _ -> :ok end
      :gen_tcp.send(peer, "E")
      :gen_tcp.close(peer)
      send(caller, :leave)
    end)
    send(caller, :leave)
    assert_receive {:DOWN, ^caller_down, :process, ^caller, :normal}, 1000
    # Neither owner can have consumed that DOWN. Admission must inspect the
    # actual original caller in each occupied fixed slot synchronously.
    assert :atomics.get(original.capacity.retired, 2) == 0
    independent = Task.async(fn ->
      try do ServiceOwner.ensure_capacity!(); :unexpected_admission
      rescue ArgumentError -> :original_dead_caller_excluded end
    end)
    assert Task.await(independent, 1000) == :original_dead_caller_excluded
    assert Process.alive?(original.owner)
    :erlang.trace(capacity, true, [:send, {:tracer, self()}])
    assert :erlang.resume_process(original.owner)
    :ok = :sys.resume(capacity)
    assert :ok = :gen_tcp.send(peer, "E")
    assert_receive {:DOWN, ^down, :process, worker, :normal}, 3000
    assert worker == original.owner
    assert_receive {:trace, ^capacity, :send, {^ticket, :capacity_retired}, ^caller}, 1000
    :erlang.trace(capacity, false, [:send])
    assert %{"state" => "clear", "charged" => 0} = ServiceCapacity.report()
  end
end
