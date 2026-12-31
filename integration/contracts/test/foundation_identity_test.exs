defmodule Foundation.IdentityTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Frame, GuestMessage, GuestSession}
  alias Foundation.Support, as: F
  @tag foundation_witness: "Q11.identity.fence"
  test "full fence has exact neutral projection and immutable domain identity" do
    fence = F.fence()
    assert GuestMessage.fence?(fence)
    refute GuestMessage.fence?(Map.delete(fence, "custody_ref"))
    refute GuestMessage.fence?(%{fence | "domain_epoch" => F.id()})
    refute GuestMessage.fence?(Map.put(fence, "provider_session_id", F.id()))
    refute GuestMessage.fence?(%{fence | "custody_ref" => %{"provider" => "fixture", "identity_sha256" => "short"}})
  end
  @tag foundation_witness: "Q11.identity.sequence"
  test "grammar rejects protocol3 and noncanonical sequence before any driver effect" do
    hello = F.hello_packet()
    assert {:ok, ^hello} = Frame.decode(Frame.encode(hello), linked: true)
    for changed <- [%{hello | "protocol" => 3}, %{hello | "delivery_seq" => "00"},
      %{hello | "delivery_seq" => "18446744073709551616"}, Map.put(hello, "replay", true)] do
      assert_raise MatchError, fn -> Frame.encode(changed) end
    end
    assert :error = Frame.decode(Frame.encode(hello), linked: false)
  end
  @tag foundation_witness: "Q11.identity.commitment"
  test "Hello reply must preserve authority, profile, principal and release independently" do
    corpus = File.read!(Path.expand("../../../contracts/frame-vectors.json", __DIR__)) |> JSON.decode!()
    request = Enum.find(corpus["vectors"], &(&1["name"] == "hello_linked_request"))["metadata"]
    reply_bytes = Enum.find(corpus["vectors"], &(&1["name"] == "hello_linked_reply"))["frame_hex"] |> Base.decode16!(case: :lower)
    assert {:ok, reply} = Frame.decode(reply_bytes, linked: true, request: request)
    assert {:ok, _} = GuestSession.admit(reply, request, 0, 1, nil)
    for field <- ~w(session_principal access_profile release_id deployment_sha256) do
      changed = put_in(reply, ["body", field], "forged")
      assert {:error, _} = GuestSession.admit(changed, request, 0, 1, nil)
    end
    for field <- ~w(worker_id authority_id authority_epoch custody_ref) do
      changed = put_in(reply, ["body", "fence", field], "forged")
      assert {:error, _} = GuestSession.admit(changed, request, 0, 1, nil)
    end
  end
end
