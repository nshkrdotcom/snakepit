defmodule Foundation.NativeTargetTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.NativeTarget

  test "each native coordinate needs an actual consistent process and native machine observation" do
    for {machine, target} <- [
          {0x8664, "x86_64-pc-windows-msvc"},
          {0xAA64, "aarch64-pc-windows-msvc"}
        ] do
      assert NativeTarget.classify!(%{
               "os" => "windows",
               "process_machine" => 0,
               "native_machine" => machine
             }) == target

      assert_raise ArgumentError, fn ->
        NativeTarget.classify!(%{
          "os" => "windows",
          "process_machine" => 0x8664,
          "native_machine" => machine
        })
      end
    end

    for {architecture, machine, target} <- [
          {"x86_64", 62, "x86_64-unknown-linux-gnu"},
          {"aarch64", 183, "aarch64-unknown-linux-gnu"}
        ] do
      observed = %{
        "os" => "linux",
        "kernel" => architecture,
        "elf_machine" => machine,
        "elf_class" => 2,
        "elf_endian" => 1,
        "wsl" => false,
        "beam_architecture" => architecture <> "-unknown-linux-gnu"
      }

      assert NativeTarget.classify!(observed) == target

      for changed <- [
            Map.put(observed, "wsl", true),
            Map.put(observed, "elf_class", 1),
            Map.put(observed, "elf_endian", 2),
            Map.put(observed, "elf_machine", 3),
            Map.put(observed, "beam_architecture", "different-target"),
            Map.put(observed, "os", "freebsd")
          ] do
        assert_raise ArgumentError, fn -> NativeTarget.classify!(changed) end
      end
    end
  end
end
