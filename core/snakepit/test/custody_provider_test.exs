defmodule Snakepit.CustodyProviderTest do
  use ExUnit.Case, async: true
  alias Snakepit.Test.GuestFixture, as: F
  alias Snakepit.Worker.Guest.State

  defp step(state, event, now),
    do:
      State.step(
        state,
        {:input, event, Enum.map(1..32, fn _ -> make_ref() end),
         %{packet: F.id("a"), scope: F.id("b"), write: <<3::128>>}},
        now
      )

  defp initial do
    State.new(
      %{id: "worker", containment: :group, ttl: nil},
      %{
        sid: <<1::128>>,
        target: %Snakepit.Core.Target{authority_id: "authority", selector: {:worker, "worker"}},
        hello: F.hello()
      },
      0
    )
  end

  test "a distinct installed provider needs no Sub-shaped identity to bind its one acquired incarnation" do
    {starting, _} = F.start(initial(), &step/3)
    facts = F.facts(starting.sid)
    refute Map.has_key?(facts.identity, :id)
    refute Map.has_key?(facts.original_identity, "namespace_id")
    {bound, effects} = step(starting, {:custody, {:acquired, starting.acquire, facts}}, 1)
    assert bound.acquired
    assert bound.hello["custody_ref"] == facts.custody_ref
    assert bound.facts.original_identity == facts.original_identity
    assert [{:bind_carrier, _, ^facts}] = Enum.filter(effects, &match?({:bind_carrier, _, _}, &1))
  end

  test "unknown provider claim, changed commitment and incomplete record never bind" do
    for change <- [
          &put_in(&1, [:custody_ref, "provider"], "not-installed"),
          &put_in(&1, [:custody_ref, "identity_sha256"], String.duplicate("f", 64)),
          &Map.put(&1, :canonical_identity, "not-the-original"),
          &Map.delete(&1, :original_identity)
        ] do
      {starting, _} = F.start(initial(), &step/3)
      facts = change.(F.facts(starting.sid))
      {refused, effects} = step(starting, {:custody, {:acquired, starting.acquire, facts}}, 1)
      refute refused.acquired
      refute Enum.any?(effects, &match?({:bind_carrier, _, _}, &1))
      assert refused.phase == :closing
    end
  end

  test "later original-provider evidence is compared as a complete retained record" do
    {starting, _} = F.start(initial(), &step/3)
    facts = F.facts(starting.sid)
    {bound, _} = step(starting, {:custody, {:acquired, starting.acquire, facts}}, 1)

    for changed <- [
          %{facts | identity: Map.put(facts.identity, :generation, 3)},
          F.facts(<<9::128>>)
        ] do
      {refused, effects} = step(bound, {:custody, {:observation, make_ref(), 1, changed}}, 2)
      assert refused.facts === facts
      assert refused.phase == :closing
      refute Enum.any?(effects, &match?({:begin, _, _}, &1))
    end
  end
end
