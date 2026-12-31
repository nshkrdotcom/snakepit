defmodule Snakepit.Qualification.NativeTarget do
  @moduledoc false
  alias Snakepit.Qualification.Packages.{Command, Files, NativeScope}
  @script Path.expand("../../../fixtures/foundation/native_target.ps1", __DIR__)

  def target!(cwd, logs, env, python), do: observation!(cwd, logs, env, python) |> classify!()

  def observation!(cwd, logs, env, python) do
    case :os.type() do
      {:unix, :linux} -> linux!(cwd, logs, env)
      {:win32, _} -> windows!(cwd, logs, env, python)
      _ -> raise ArgumentError, "unsupported native host"
    end
  end

  def classify!(%{"os" => "windows", "process_machine" => 0, "native_machine" => machine}) do
    case machine do
      0x8664 -> "x86_64-pc-windows-msvc"
      0xAA64 -> "aarch64-pc-windows-msvc"
      _ -> raise ArgumentError, "unsupported Windows native machine"
    end
  end

  def classify!(%{"os" => "linux", "kernel" => kernel, "elf_machine" => machine,
                  "elf_class" => 2, "elf_endian" => 1, "wsl" => false, "beam_architecture" => beam}) do
    unless is_binary(beam) and String.starts_with?(beam, kernel <> "-"),
      do: raise(ArgumentError, "BEAM target differs from its actual process/native machine")
    case {kernel, machine} do
      {"x86_64", 62} -> "x86_64-unknown-linux-gnu"
      {"aarch64", 183} -> "aarch64-unknown-linux-gnu"
      _ -> raise ArgumentError, "process and native kernel machine differ"
    end
  end

  def classify!(_), do: raise(ArgumentError, "emulated or unsupported native process")

  defp windows!(cwd, logs, env, python) do
    script = Files.read(@script, 16_384)
    tool = System.find_executable("powershell.exe") || raise ArgumentError, "native Windows PowerShell required"
    pid = System.pid() |> String.to_integer()
    helper = Path.expand("../../../qualification/packages/fixtures/native_scope.py", __DIR__)
    {output, receipt} = NativeScope.run!(Path.expand(tool), ["-NoProfile", "-NonInteractive", "-File", @script,
      "-OwnerPid", Integer.to_string(pid)], cwd, env, logs, python, helper, 10_000)
    true = byte_size(output) <= 16_384
    evidence = Files.json(output)
    Files.keys!(evidence, ~w(schema owner_pid process_machine native_machine))
    true = evidence["schema"] == "snakepit.native-machine/1" and evidence["owner_pid"] == pid
    evidence |> Map.put("os", "windows") |> Map.put("probe_sha256", Files.sha(script))
      |> Map.put("command", receipt)
  end

  defp linux!(cwd, logs, env) do
    # /proc/self/exe addresses this actual BEAM process. The ELF machine is
    # independent of tool version strings and architecture environment values.
    <<127, "ELF", class, endian, _::binary-size(10), _type::little-16,
      machine::little-16, _::binary>> = File.open!("/proc/self/exe", [:read, :binary], &IO.binread(&1, 64))
    tool = System.find_executable("uname") || raise ArgumentError, "native uname required"
    # This fixed native uname probe has no child-producing operation. Build,
    # PowerShell/Add-Type, signing and consumer commands use NativeScope.
    {output, receipt} = Command.run!(Path.expand(tool), ["-m"], cwd, env, logs, 2_000)
    true = byte_size(output) <= 4096
    release = File.read!("/proc/sys/kernel/osrelease")
    true = byte_size(release) <= 4096
    %{"os" => "linux", "kernel" => String.trim(output), "elf_machine" => machine,
      "beam_architecture" => to_string(:erlang.system_info(:system_architecture)),
      "elf_class" => class, "elf_endian" => endian, "owner_pid" => String.to_integer(System.pid()),
      "wsl" => String.contains?(String.downcase(release), "microsoft"),
      "command" => receipt}
  end
end
