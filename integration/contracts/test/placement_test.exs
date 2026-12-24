defmodule Contract.PlacementTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Outcome, Placement, Target}

  test "a peer may spend time but cannot replace the authority of an in-flight request" do
    member = %{node: "west", authority_id: "service", authority_epoch: "term-7"}

    target = %Target{
      node: member.node,
      authority_id: member.authority_id,
      selector: {:worker, "one"}
    }

    req = Contract.Client.request("echo", 12, 100)
    envelope = %Placement{target: target, authority_epoch: member.authority_epoch, request: req}
    assert {:ok, sent} = Placement.forward(envelope, member, 31)
    assert sent.request.budget_ms == 69
    assert {:error, _} = Placement.forward(sent, member, 69)
    replacement = %{member | authority_epoch: "term-8"}
    assert {:error, _} = Placement.forward(sent, replacement, 0)
    assert {:error, _} = Placement.forward(sent, %{member | node: "east"}, 0)
    reply = Outcome.completed(sent.request, 12)
    assert ^reply = Placement.settle(sent, member, reply)
    assert %{status: :unknown} = Placement.settle(sent, replacement, reply)
    assert %{status: :unknown} = Placement.settle(sent, member, %{reply | attempt_id: "other"})
    assert {:error, %{code: :not_implemented}} = Placement.dispatch(sent)
  end
end
