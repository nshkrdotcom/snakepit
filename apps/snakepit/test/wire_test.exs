defmodule Snakepit.Value.WireTest do
  use ExUnit.Case, async: true
  alias Snakepit.Value.Wire

  test "Elixir and guest use the same valid and invalid value corpus" do
    path = Application.app_dir(:snakepit, "priv/contract/values-v1.json")
    corpus = path |> File.read!() |> JSON.decode!()

    Enum.each(corpus["valid"], fn node ->
      assert {:ok, value} = Wire.decode(node)
      assert Wire.encode(value) == {:ok, node}
    end)

    Enum.each(corpus["invalid"], fn node -> assert {:error, _} = Wire.decode(node) end)
  end
end
