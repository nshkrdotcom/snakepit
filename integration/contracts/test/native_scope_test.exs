defmodule Snakepit.Qualification.NativeScopeTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.Packages.{Files, NativeScope}

  test "argv commitments match independently executed Python ASCII and surrogate escaping" do
    path = Path.expand("../qualification/packages/fixtures/native_scope_argv.json", __DIR__)
    corpus = Files.read_json(path)
    assert corpus["schema"] == "snake.native-scope.argv-vectors/1"
    for vector <- corpus["vectors"] do
      assert Files.sha(vector["ascii_json"]) == vector["sha256"]
      assert NativeScope.argv_sha256(vector["argv"]) == vector["sha256"]
    end
  end

  test "retained native Windows routes never become invented local worker paths" do
    assert NativeScope.route_key!("C:\\Python\\private env\\Scripts\\python.exe") ==
      "C:/Python/private env/Scripts/python.exe"
    assert NativeScope.route_key!("C:/Python/private env/Scripts/python.exe") ==
      "C:/Python/private env/Scripts/python.exe"
    assert NativeScope.route_key!("/tmp/native\\filename") == "/tmp/native\\filename"
    assert_raise MatchError, fn -> NativeScope.route_key!("relative/python") end
  end
end
