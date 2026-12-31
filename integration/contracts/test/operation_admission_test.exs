defmodule Snakepit.Qualification.OperationAdmissionTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.Packages.{Command, CommandLane, Files, Operation}
  @sources Path.expand("../lib/snakepit/qualification/packages", __DIR__)

  defp directory do
    path = Path.join(System.tmp_dir!(), "pit-operation-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower))
    File.mkdir!(path)
    on_exit(fn ->
      # A failed fixture must not erase original receipts while an acquired
      # command still owns native resources. Unresolved suites retain the path.
      if CommandLane.snapshot().outstanding == 0, do: File.rm_rf!(path)
    end)
    path
  end

  test "a completed original operation releases admission only after its retirement check" do
    root = directory()
    active = Path.join(root, "fixture/active/lease.json")
    observer = self()
    task = Task.async(fn ->
      Operation.with_admission!(root, "fixture", "held retirement", fn -> :copied_result end, fn ->
        send(observer, {:retirement_entered, self()})
        receive do :original_retired -> :ok end
      end)
    end)
    assert_receive {:retirement_entered, worker}, 1000
    original = Files.read(active)
    assert_raise ArgumentError, fn ->
      Operation.with_admission!(root, "fixture", "replacement", fn -> flunk("replacement admitted") end, fn -> :ok end)
    end
    assert Files.read(active) == original
    send(worker, :original_retired)
    assert Task.await(task) == :copied_result
    refute File.exists?(Path.dirname(active))
    assert :next == Operation.with_admission!(root, "fixture", "successor", fn -> :next end, fn -> :ok end)
  end

  test "a lost original VM retains actual filesystem admission against a new VM" do
    root = directory()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: false])
    {:ok, {{127, 0, 0, 1}, port}} = :inet.sockname(listener)
    first = Task.async(fn ->
      child(root, "original", """
      Operation.with_admission!(#{inspect(root)}, "fixture", "original", fn ->
        {:ok, peer} = :gen_tcp.connect({127,0,0,1}, #{port}, [:binary, active: false], 5_000)
        :ok = :gen_tcp.send(peer, "ORIGINAL_ENTERED")
        {:ok, "E"} = :gen_tcp.recv(peer, 1, 10_000)
        :gen_tcp.close(peer)
        System.halt(23)
      end, fn -> :ok end)
      """)
    end)
    {:ok, peer} = :gen_tcp.accept(listener, 5000)
    :gen_tcp.close(listener)
    on_exit(fn -> :gen_tcp.send(peer, "E"); :gen_tcp.close(peer) end)
    assert {:ok, "ORIGINAL_ENTERED"} = :gen_tcp.recv(peer, 16, 5000)
    original = Files.read(Path.join(root, "fixture/active/lease.json"))
    assert :ok = :gen_tcp.send(peer, "E")
    assert {:failed, _} = Task.await(first, 10_000)
    [path] = Path.wildcard(Path.join(root, "original-commands/*.owner-down.json"))
    receipt = Files.read_json(path)
    assert receipt["exit"] == 23 and receipt["root_exit_observed"] and receipt["output_complete"] and
      receipt["owner_down_observed"] and receipt["native_retirement_verified"]
    # A new VM has neither ETS nor persistent_term from the original one.
    # The actual exclusive directory still refuses it before its effect.
    {:ok, output, receipt} = child(root, "successor", """
    try do
      Operation.with_admission!(#{inspect(root)}, "fixture", "successor", fn ->
        IO.puts("UNEXPECTED_EFFECT")
      end, fn -> :ok end)
    rescue
      ArgumentError -> IO.puts("ORIGINAL_ADMISSION_RETAINED")
    end
    """)
    assert String.trim(output) == "ORIGINAL_ADMISSION_RETAINED"
    assert receipt["exit"] == 0 and receipt["owner_down_observed"] and receipt["native_retirement_verified"]
    assert Files.read(Path.join(root, "fixture/active/lease.json")) == original
  end

  test "failed retirement and an incomplete original publication never become stale leases" do
    root = directory()
    assert_raise ArgumentError, fn ->
      Operation.with_admission!(root, "fixture", "unresolved", fn -> :result end,
        fn -> raise ArgumentError, "original root still owns handles" end)
    end
    assert File.regular?(Path.join(root, "fixture/active/lease.json"))
    File.mkdir_p!(Path.join(root, "incomplete/active"))
    for scope <- ["fixture", "incomplete"] do
      assert_raise ArgumentError, fn ->
        Operation.with_admission!(root, scope, "successor", fn -> flunk("effect admitted") end, fn -> :ok end)
      end
    end
  end

  test "Linux account selection rejects ambiguous identities and never accepts an environment home" do
    status = "Name:\tbeam.smp\nUid:\t1000\t1000\t1000\t1000\n"
    passwd = "fixture:x:1000:1000:Fixture:/approved/account:/bin/sh\n"
    assert Operation.linux_admission_root!(status, passwd) ==
      "/approved/account/.snake-foundation/qualification-admission"
    for {changed_status, changed_passwd} <- [
      {"Uid:\t1000\t0\t1000\t1000\n", passwd},
      {status <> "Uid:\t1000\t1000\t1000\t1000\n", passwd},
      {status, passwd <> passwd}, {status, String.replace(passwd, "/approved/account", "relative")},
      {status, "different:x:1001:1001:Other:/different:/bin/sh\n"}
    ] do
      assert_raise ArgumentError, fn -> Operation.linux_admission_root!(changed_status, changed_passwd) end
    end
  end

  test "fresh VMs with different launcher homes observe the same actual admission authority" do
    root = directory()
    expected = "AUTHORITY=" <> Operation.admission_root!()
    # Only the child environment changes; this async suite never mutates the
    # parent VM's HOME/profile variables or the approved account authority.
    for suffix <- ["one", "two"] do
      home = Path.join(root, suffix)
      File.mkdir!(home)
      env = for key <- ~w(HOME USERPROFILE APPDATA LOCALAPPDATA XDG_STATE_HOME), do: {key, home}
      assert {:ok, output, receipt} = child(root, "identity-" <> suffix,
        "IO.puts(\"AUTHORITY=\" <> Operation.admission_root!())\n", env)
      assert String.trim(output) == expected
      assert receipt["exit"] == 0 and receipt["owner_down_observed"] and receipt["native_retirement_verified"]
    end
  end

  defp child(root, name, body, env \\ []) do
    executable = System.find_executable("elixir") || raise("actual Elixir host required")
    script = Path.join(root, name <> ".exs")
    prelude = Enum.map_join(~w(files.ex command_lane.ex operation.ex), "\n", fn file ->
      "Code.require_file(" <> inspect(Path.join(@sources, file)) <> ")"
    end)
    File.write!(script, prelude <> "\nalias Snakepit.Qualification.Packages.Operation\n" <> body)
    {output, receipt} = Command.run!(executable, [script], root, env, Path.join(root, name <> "-commands"), 20_000)
    {:ok, output, receipt}
  rescue
    error in ArgumentError -> {:failed, Exception.message(error)}
  end
end
