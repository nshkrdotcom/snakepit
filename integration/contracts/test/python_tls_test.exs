defmodule Snakepit.PythonTLSTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.Certificates

  @tag :slow
  test "Python SDK negotiates mutual TLS and retains socket and deadline ownership" do
    python =
      System.find_executable("python3.13") || System.find_executable("python3") ||
        System.find_executable("python") || flunk("Python 3.13+ is required")

    script = Path.expand("../../../python/tests/tls_native.py", __DIR__)

    Certificates.with_python!(fn root ->
      {output, status} = System.cmd(python, ["-I", "-B", script, root], stderr_to_stdout: true)
      assert status == 0, output
    end)
  end
end
