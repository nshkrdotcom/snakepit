defmodule Snakepit.Qualification.NativeIdentity do
  @moduledoc "Actual still-live owner/Python process observation; build labels are not native-machine evidence."
  alias Snakepit.Qualification.Packages.{Files, Command}
  @root Path.expand("../../../../..", __DIR__)
  @helper Path.join(@root, "integration/contracts/qualification/packages/fixtures/capture_command.py")
  @runner Path.join(@root, "tools/observe_native_process.py")
  @observer Path.join(@root, "tools/native_process.py")
  @targets ~w(x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu x86_64-pc-windows-msvc aarch64-pc-windows-msvc)

  def run!(host, output, env \\ []) do
    Files.fresh!(output)
    target = host["target"]
    unless target in @targets, do: Files.fail("unsupported native runtime target")
    parent = System.pid() |> String.to_integer()
    nonce = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
    python = Files.artifact(host["tools"]["python"])
    runner = Files.artifact(@runner)
    observer = Files.artifact(@observer)
    input = %{"schema" => "snakepit.foundation.native-runtime-input/1",
      "parent_process_id" => parent, "target" => target, "nonce" => nonce,
      "python_executable_sha256" => python["sha256"],
      "runner_sha256" => runner["sha256"], "observer_sha256" => observer["sha256"]}
    input_path = Path.join(output, "input.json")
    Files.write_json(input_path, input)
    {raw, command} = Command.machine!(host["tools"]["python"], ["-I", "-B", @runner, input_path],
      @root, env, Path.join(output, "commands"), host["tools"]["python"], @helper, 30_000)
    report = Files.json(raw)
    validate!(report, input, Files.sha(Files.read(input_path)), command)
    unless python == Files.artifact(host["tools"]["python"]) and runner == Files.artifact(@runner) and
      observer == Files.artifact(@observer), do: Files.fail("native observer/tool source changed")
    path = Path.join(output, "observation.json")
    Files.write_json(path, report)
    %{"observation" => Files.artifact(path), "input" => Files.artifact(input_path),
      "command" => command, "python" => python, "runner" => runner, "observer" => observer}
  end

  @doc false
  def validate!(report, input, input_sha, command) do
    Files.keys!(report, ~w(schema input_sha256 nonce target parent python python_version python_executable runner_sha256 observer_sha256 parent_exit_observed observer_handles_closed))
    unless report["schema"] == "snakepit.foundation.native-runtime/1" and
      report["input_sha256"] == input_sha and report["nonce"] == input["nonce"] and
      report["target"] == input["target"] and report["runner_sha256"] == input["runner_sha256"] and
      report["observer_sha256"] == input["observer_sha256"] and
      report["observer_handles_closed"] == true and report["parent_exit_observed"] == false,
      do: Files.fail("native runtime observation is stale, incomplete or from different source")
    unless match?([3, 13, patch] when is_integer(patch) and patch >= 0, report["python_version"]) and
      is_binary(report["python_executable"]) and Path.type(report["python_executable"]) == :absolute,
      do: Files.fail("selected Python native interpreter identity differs")
    validate_process!(report["parent"], input["parent_process_id"], input["target"])
    validate_process!(report["python"], command["os_pid"], input["target"])
    unless report["python"]["observation"]["executable_sha256"] == input["python_executable_sha256"] and
      command["executable_sha256"] == input["python_executable_sha256"] and
      command["root_exit_observed"] == true and command["pipe_transports_closed"] == true and
      command["state"] == "exited" and command["exit"] == 0,
      do: Files.fail("actual Python process/command image or observed exit differs")
    :ok
  end

  defp validate_process!(process, expected_pid, target) do
    Files.keys!(process, ~w(schema process_id os architecture target native emulated observation))
    unless process["schema"] == "sub.foundation.native-process/1" and
      process["process_id"] == expected_pid and is_integer(expected_pid) and expected_pid > 0 and
      process["target"] == target and process["native"] == true and process["emulated"] == false and
      is_map(process["observation"]) and Files.digest?(process["observation"]["executable_sha256"]),
      do: Files.fail("actual original process identity or native machine observation differs")
    observation = process["observation"]
    suffix = case process["os"] do
      "linux" ->
        Files.keys!(observation, ~w(elf_machine elf_header_sha256 executable_sha256 executable_bytes start_ticks kernel_machine kernel_release))
        machine = if process["architecture"] == "x86_64", do: 62, else: 183
        unless observation["elf_machine"] == machine and observation["kernel_machine"] == process["architecture"] and
          Files.digest?(observation["elf_header_sha256"]) and is_integer(observation["start_ticks"]) and
          observation["start_ticks"] > 0 and is_binary(observation["kernel_release"]) and
          byte_size(observation["kernel_release"]) in 1..256 and
          not String.contains?(String.downcase(observation["kernel_release"]), "microsoft"),
          do: Files.fail("native Linux original image/kernel evidence differs")
        "unknown-linux-gnu"
      "windows" ->
        Files.keys!(observation, ~w(process_machine native_machine creation_filetime image_path pe_machine executable_sha256 executable_bytes))
        machine = if process["architecture"] == "x86_64", do: 0x8664, else: 0xAA64
        unless observation["process_machine"] == 0 and observation["native_machine"] == machine and
          observation["pe_machine"] == machine and is_integer(observation["creation_filetime"]) and
          observation["creation_filetime"] > 0 and is_binary(observation["image_path"]) and
          byte_size(observation["image_path"]) in 1..8192,
          do: Files.fail("native Windows original image/process-machine evidence differs")
        "pc-windows-msvc"
      _ -> Files.fail("unsupported native observed OS")
    end
    unless is_integer(observation["executable_bytes"]) and observation["executable_bytes"] in 20..536_870_912,
      do: Files.fail("bounded original process image evidence required")
    unless process["architecture"] in ~w(x86_64 aarch64) and
      process["architecture"] <> "-" <> suffix == target,
      do: Files.fail("actual process/kernel native machine differs from requested target")
  end

  @doc false
  def validate_rustc!(value, target) when is_binary(value) and byte_size(value) <= 16_384 do
    lines = String.split(String.trim(value), ~r/\r?\n/)
    unless target in @targets and
      String.starts_with?(hd(lines), "rustc 1.98.0 ") and
      Enum.filter(lines, &String.starts_with?(&1, "host:")) == ["host: " <> target] and
      Enum.filter(lines, &String.starts_with?(&1, "release:")) == ["release: 1.98.0"],
      do: Files.fail("actual rustc release/host differs from selected native target")
    :ok
  end
  def validate_rustc!(_, _), do: Files.fail("bounded rustc verbose identity required")
end
