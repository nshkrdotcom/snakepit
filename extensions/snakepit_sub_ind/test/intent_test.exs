defmodule Snakepit.Managed.IntentTest do
  use ExUnit.Case, async: true
  alias Snakepit.Managed.Intent

  @tag :tmp_dir
  test "an operator slot survives restart until the matching final is durable", %{tmp_dir: dir} do
    path = Path.join(dir, "slot")
    intent = %{"anchor" => %{"session_id" => "original"}, "containment" => "group"}
    assert :ok = Intent.reserve(path, intent)
    assert {:error, :eexist} = Intent.reserve(path, intent)
    assert {:error, _} = Intent.retire(path, "original")
    assert {:error, _} = Intent.confirm(path, "other", :group)
    assert :ok = Intent.confirm(path, "original", :group)
    assert {:ok, %{"confirmed" => "group"}} = Intent.load(path)
    assert :ok = Intent.retire(path, "original")
    refute File.exists?(path)
  end
end
