defmodule Foundation.RenewalTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.GuestSession
  alias Snakepit.Worker.Guest.State
  alias Foundation.Support, as: F

  defp grant do
    %{
      mode: "managed_lease",
      until: 30_000,
      hard: 60_000,
      reserve: 500,
      ttl: 30_000,
      sequence: 1,
      renewal_origin: 5000,
      timer: make_ref(),
      renew_timer: make_ref(),
      pending: false,
      due: false
    }
  end

  test "managed renewal is anchored to original send and decreases the hard horizon" do
    fence = F.fence()
    request = %{"fence" => fence, "renewal_seq" => "1"}

    receipt = %{
      "fence" => fence,
      "renewal_seq" => "1",
      "lease_ms" => 30_000,
      "grant_remaining_ms" => 30_000,
      "hard_remaining_ms" => 55_000
    }

    assert {:ok, renewed} = GuestSession.renew(grant(), receipt, request, 7000)
    assert renewed.until == 35_000
    assert renewed.hard == 60_000
    assert {:error, _} = GuestSession.renew(renewed, receipt, request, 8000)

    assert {:error, _} =
             GuestSession.renew(grant(), %{receipt | "lease_ms" => 30_001}, request, 7000)

    assert {:error, _} =
             GuestSession.renew(grant(), %{receipt | "renewal_seq" => "2"}, request, 7000)
  end

  defp ready do
    sid = <<1::128>>

    profile = %{
      id: "fixture",
      ttl: nil,
      guest_ttl: 30_000,
      containment: :group,
      hard_ms: 60_000,
      reserve_ms: 500
    }

    facts = %{
      identity: %{
        id: sid,
        incarnation: <<2::128>>,
        host: "fixture",
        namespace: nil,
        attachment_epoch: 1
      },
      freshness: :authoritative,
      containment_actual: :group,
      final: nil
    }

    facts =
      Snakepit.Custody.seal_identity(facts, "fixture", %{
        "provider" => "fixture",
        "id" => Base.encode16(sid)
      })

    base = State.new(profile, %{target: nil, sid: sid, hello: %{}}, 0)

    %{
      base
      | phase: :ready,
        acquired: true,
        facts: facts,
        session: F.fence(),
        guest_grant: grant()
    }
  end

  defp step(state, event, now) do
    State.step(
      state,
      {:input, event, Enum.map(1..64, fn _ -> make_ref() end),
       %{packet: F.id(), write: <<3::128>>, scope: F.id()}},
      now
    )
  end

  test "current application work delays guest renewal while custody proof can progress" do
    state = %{ready() | active: %{request: F.request(), deadline: 15_000, dispatched: true}}
    {waiting, effects} = step(state, {:timer, state.guest_grant.renew_timer}, 5000)
    assert [{:custody, token, :status, 30_000, _}] = effects
    {proved, effects} = step(waiting, {:custody, {:result, token, :status, state.facts}}, 6000)
    assert proved.guest_grant.due
    refute proved.guest_grant.pending
    refute Enum.any?(effects, &match?({:encode, _, %{"method" => "renew"}}, &1))
    assert proved.lease == nil
  end

  test "Remote Direct native proof is status of the original owner, never a fabricated lease" do
    state = ready()

    {waiting, [{:custody, token, :status, 30_000, _}]} =
      step(state, {:timer, state.guest_grant.renew_timer}, 5000)

    assert waiting.lease == nil
    {proved, effects} = step(waiting, {:custody, {:result, token, :status, state.facts}}, 6000)
    assert proved.lease == nil

    assert Enum.any?(
             effects,
             &match?({:encode, _, %{"method" => "renew", "body" => %{"renewal_seq" => "2"}}}, &1)
           )

    assert proved.guest_grant.renewal_origin == 6000
  end
end

if System.get_env("SNAKEPIT_NATIVE_QUALIFICATION") == "1" do
  defmodule Foundation.NativeRenewalTest do
    use ExUnit.Case, async: true
    @moduletag timeout: 90_000
    test "Python handler remains entered across a matching native protected proof" do
      assert %{"state" => "executed_passed", "language" => "python"} =
               Snakepit.Qualification.NativeRenewal.run(
                 Foundation.Support.host(),
                 "python",
                 Path.join(System.fetch_env!("SNAKEPIT_FOUNDATION_OUTPUT"), "native-python")
               )
    end

    test "Rust handler remains entered across a matching native protected proof" do
      assert %{"state" => "executed_passed", "language" => "rust"} =
               Snakepit.Qualification.NativeRenewal.run(
                 Foundation.Support.host(),
                 "rust",
                 Path.join(System.fetch_env!("SNAKEPIT_FOUNDATION_OUTPUT"), "native-rust")
               )
    end
  end
end
