defmodule Snakepit.DirectProfileTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Catalog, Definition, OperationRef}

  defmodule Provider do
    def launch(profile, %{observer: observer}) do
      send(observer, {:launch, profile.id})
      {:ok, :accepted}
    end
  end

  defp profile(id) do
    release = String.duplicate("a", 64)

    definition = %Definition{
      ref: OperationRef.new("operation", "interface"),
      binding_id: "binding",
      adapter: __MODULE__,
      spec: %{},
      result: :copy
    }

    {:ok, catalog} = Catalog.new(release, "deployment", [definition])

    %{
      id: id,
      exe: "/explicit/program",
      argv: [],
      env: %{},
      catalog: catalog,
      digest: String.duplicate("b", 64),
      release: release
    }
  end

  test "all supported identity byte boundaries reach the selected provider" do
    assert {:ok, :accepted} =
             Snakepit.Direct.start_link(Map.delete(profile("default-env"), :env), %{
               provider: Provider,
               observer: self()
             })

    assert_receive {:launch, "default-env"}

    for id <- [
          "x",
          String.duplicate("x", 128),
          String.duplicate("x", 129),
          String.duplicate("x", 256),
          String.duplicate("é", 128)
        ] do
      assert {:ok, :accepted} =
               Snakepit.Direct.start_link(profile(id), %{provider: Provider, observer: self()})

      assert_receive {:launch, ^id}
    end
  end

  test "invalid identity and unsupported callback never acquire custody" do
    for id <- ["", String.duplicate("x", 257), <<255>>] do
      assert {:error, %{code: :invalid_profile}} =
               Snakepit.Direct.start_link(profile(id), %{provider: Provider, observer: self()})
    end

    assert {:error, %{code: :unsupported}} = Snakepit.Direct.reclaim(%{provider: Provider})

    assert {:error, %{code: :invalid_custody}} =
             Snakepit.Direct.start_link(profile("valid"), %{provider: DoesNotExist})

    refute_received {:launch, _}
  end

  test "scope owners retain public labels and reject invalid identities before effects" do
    assert {:error, %{code: :invalid_target}} =
             Snakepit.Worker.Guest.open_scope(nil, "generic-core-id", [])

    for owner <- ["", String.duplicate("x", 257), <<255>>] do
      assert {:error, %{code: :invalid_scope}} = Snakepit.Worker.Guest.open_scope(nil, owner, [])
    end
  end
end
