defmodule Snakepit.Qualification.NativeIdentityTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.NativeIdentity

  # These are validator fixtures, not native process observations or positive
  # host qualification. The Python tool tests own actual process observations.
  defp fixture do
    target = "x86_64-unknown-linux-gnu"
    sha = String.duplicate("a", 64)
    process = fn pid -> %{"schema" => "sub.foundation.native-process/1", "process_id" => pid,
      "os" => "linux", "architecture" => "x86_64", "target" => target,
      "native" => true, "emulated" => false,
      "observation" => %{"executable_sha256" => sha, "elf_machine" => 62, "elf_header_sha256" => sha,
        "executable_bytes" => 4096, "start_ticks" => 123, "kernel_machine" => "x86_64", "kernel_release" => "native-test-fixture"}} end
    input = %{"target" => target, "nonce" => String.duplicate("b", 32), "parent_process_id" => 101,
      "python_executable_sha256" => sha, "runner_sha256" => sha, "observer_sha256" => sha}
    command = %{"os_pid" => 102, "executable_sha256" => sha, "root_exit_observed" => true,
      "state" => "exited", "exit" => 0, "pipe_transports_closed" => true}
    report = %{"schema" => "snakepit.foundation.native-runtime/1", "input_sha256" => sha,
      "nonce" => input["nonce"], "target" => target, "parent" => process.(101), "python" => process.(102),
      "python_version" => [3, 13, 5], "python_executable" => Path.expand("python3.13"),
      "runner_sha256" => sha, "observer_sha256" => sha,
      "parent_exit_observed" => false, "observer_handles_closed" => true}
    {report, input, sha, command}
  end

  test "native observation binds fresh nonce, original owner PID and actual Python command PID" do
    {report, input, sha, command} = fixture()
    assert :ok = NativeIdentity.validate!(report, input, sha, command)
    for changed <- [Map.put(report, "nonce", String.duplicate("c", 32)),
                    put_in(report, ["parent", "process_id"], 103),
                    put_in(report, ["python", "process_id"], 104)] do
      assert_raise ArgumentError, fn -> NativeIdentity.validate!(changed, input, sha, command) end
    end
  end

  test "emulation, machine mismatch and unclosed observation handles cannot qualify" do
    {report, input, sha, command} = fixture()
    for changed <- [put_in(report, ["python", "emulated"], true),
                    put_in(report, ["parent", "architecture"], "aarch64"),
                    Map.put(report, "observer_handles_closed", false),
                    Map.put(report, "parent_exit_observed", true)] do
      assert_raise ArgumentError, fn -> NativeIdentity.validate!(changed, input, sha, command) end
    end
  end

  test "different executable and missing actual observer command exit remain failures" do
    {report, input, sha, command} = fixture()
    for changed <- [Map.put(command, "executable_sha256", String.duplicate("d", 64)),
                    Map.put(command, "root_exit_observed", false), Map.put(command, "pipe_transports_closed", false),
                    Map.put(command, "exit", 1)] do
      assert_raise ArgumentError, fn -> NativeIdentity.validate!(report, input, sha, changed) end
    end
  end

  test "Windows machine observations reject emulation and mismatched PE bytes despite matching labels" do
    {report, input, sha, command} = fixture()
    target = "aarch64-pc-windows-msvc"
    input = Map.put(input, "target", target)
    report = Map.put(report, "target", target)
    observation = %{"process_machine" => 0, "native_machine" => 0xAA64, "pe_machine" => 0xAA64,
      "creation_filetime" => 123, "image_path" => "C:\\native\\python.exe",
      "executable_sha256" => sha, "executable_bytes" => 4096}
    report = Enum.reduce(["parent", "python"], report, fn key, value ->
      update_in(value, [key], &Map.merge(&1, %{"os" => "windows", "architecture" => "aarch64",
        "target" => target, "observation" => observation}))
    end)
    assert :ok = NativeIdentity.validate!(report, input, sha, command)
    for changed <- [put_in(report, ["parent", "observation", "process_machine"], 0x8664),
                    put_in(report, ["python", "observation", "pe_machine"], 0x8664)] do
      assert_raise ArgumentError, fn -> NativeIdentity.validate!(changed, input, sha, command) end
    end
  end

  test "rustc verbose host must match the selected native target exactly once" do
    target = "x86_64-unknown-linux-gnu"
    identity = "rustc 1.98.0 (actual-hash actual-date)\nhost: #{target}\nrelease: 1.98.0\n"
    assert :ok = NativeIdentity.validate_rustc!(identity, target)
    for changed <- [String.replace(identity, "host: #{target}", "host: aarch64-unknown-linux-gnu"),
                    identity <> "host: #{target}\n", String.replace(identity, "release: 1.98.0", "release: 1.97.0")] do
      assert_raise ArgumentError, fn -> NativeIdentity.validate_rustc!(changed, target) end
    end
  end
end
