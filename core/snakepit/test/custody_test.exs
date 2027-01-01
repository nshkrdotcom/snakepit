defmodule Snakepit.CustodyTest do
  use ExUnit.Case, async: true
  alias Snakepit.Custody

  test "the neutral port commits the full validated provider record canonically" do
    record = %{
      "provider" => "fixture.owner",
      "owner_id" => "owner",
      "generation" => String.duplicate("7", 32),
      "obligation_id" => String.duplicate("a", 32)
    }

    identity = Custody.seal_identity(%{local_token: :original}, "fixture.owner", record)
    assert identity.original_identity == record
    assert identity.local_token == :original
    assert identity.canonical_identity == Snakepit.Core.Frame.canonical_map_payload(record)

    expected =
      :crypto.hash(:sha256, [
        "snakepit-custody/1",
        <<0, byte_size(identity.canonical_identity)::32>>,
        identity.canonical_identity
      ])
      |> Base.encode16(case: :lower)

    assert identity.custody_ref == %{"provider" => "fixture.owner", "identity_sha256" => expected}

    changed =
      Custody.seal_identity(%{}, "fixture.owner", %{
        record
        | "generation" => String.duplicate("8", 32)
      })

    refute changed.custody_ref == identity.custody_ref
    assert_raise MatchError, fn -> Custody.seal_identity(%{}, "other.owner", record) end

    assert_raise MatchError, fn ->
      Custody.seal_identity(
        %{},
        "fixture.owner",
        Map.put(record, "unbounded", String.duplicate("x", 4097))
      )
    end
  end

  test "neutral failures preserve typed evidence without interpreting a provider receipt" do
    reason = Snakepit.Core.Error.new(:cleanup_unconfirmed)
    token = make_ref()
    identity = %{obligation: "original"}

    assert Custody.failure(reason, :possible, [token], identity) ==
             %{reason: reason, effect: :possible, pending: [token], identity: identity}

    assert Custody.failure(%{code: :spawn_failed, retry: :safe}, :possible, [], nil).reason.code ==
             :custody_failed
  end
end
