defmodule Snakepit.DirectProfileTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Catalog, Definition, OperationRef}
  alias Snakepit.Worker.Guest

  defmodule Provider do
    def launch(profile, %{observer: observer}) do
      send(observer, {:launch, profile.id})
      {:ok, :accepted}
    end
  end

  defp profile(id) do
    release = String.duplicate("a", 64)

    definition = %Definition{
      ref:
        OperationRef.new(
          "operation",
          "c796d37c6d491e8f0c6e9b83eed34c15c0f377f9f0f3cbb3216fbbf776da6325"
        ),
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
      release: release,
      principal: %{
        "kind" => "local_host",
        "subject" => "application",
        "tenant" => nil,
        "delegation_id" => nil
      },
      handler: %{
        "allowed_access_profiles" => ["contract_bound"],
        "capabilities" => %{"copied" => true, "serial" => true, "scoped_buffer" => true},
        "supported_limits" => Snakepit.Core.GuestMessage.limits(),
        "configured_hard_ms" => 86_400_000,
        "session_principal_policy_ref" => "approved-fixture"
      }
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

  test "an explicitly admitted constrained copied service needs no generated catalog" do
    original = profile("constrained")

    limits =
      Map.merge(
        original.handler["supported_limits"],
        %{"payload_handles" => 0, "live_handles" => 0, "scopes" => 0}
      )

    handler = %{
      original.handler
      | "allowed_access_profiles" => ["constrained_service"],
        "capabilities" => %{"copied" => true, "serial" => true, "scoped_buffer" => false},
        "supported_limits" => limits
    }

    selected =
      Map.merge(original, %{
        catalog: nil,
        handler: handler,
        access_profile: "constrained_service",
        admission_policy: fn _, _, _ -> {:error, :refused} end
      })

    assert {:ok, :accepted} =
             Snakepit.Direct.start_link(selected, %{provider: Provider, observer: self()})

    assert_receive {:launch, "constrained"}

    assert {:error, %{code: :invalid_profile}} =
             Snakepit.Direct.start_link(
               Map.delete(selected, :admission_policy),
               %{provider: Provider, observer: self()}
             )

    refute_received {:launch, _}
  end

  test "scope owners retain public labels and reject invalid identities before effects" do
    assert {:error, %{code: :invalid_target}} =
             Guest.open_scope(nil, "generic-core-id", [])

    for owner <- ["", String.duplicate("x", 257), <<255>>] do
      assert {:error, %{code: :invalid_scope}} = Guest.open_scope(nil, owner, [])
    end
  end
end
