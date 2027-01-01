defmodule Foundation.SettlementTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Attempt, Outcome}
  alias Foundation.Support, as: F

  test "loss on either side of dispatch settles once and cannot reopen delivery" do
    request = F.request()
    initial = Attempt.new(request)
    {denied, _} = Attempt.step(initial, :authority_down)
    assert denied.outcome.status == :rejected
    {sent, [:dispatch]} = Attempt.step(initial, :dispatch)
    {lost, _} = Attempt.step(sent, :authority_down)
    assert lost.outcome.status == :unknown

    for settled <- [denied, lost],
        event <- [:dispatch, :deadline, {:reply, Outcome.completed(request, 1)}] do
      assert {^settled, []} = Attempt.step(settled, event)
    end
  end

  test "real fixture effect precedes dropped terminal and cannot cause infrastructure replay" do
    {endpoint, book} = F.endpoint()
    request = F.request("drop", "one marker")
    assert %Outcome{status: :unknown} = Snakepit.Worker.Endpoint.invoke(endpoint, request)
    assert_receive {:foundation_effect, attempt, _}
    assert attempt == request.attempt_id
    assert [{_, ^attempt, _}] = F.history(book)
    assert %Outcome{status: :rejected} = Snakepit.Worker.Endpoint.invoke(endpoint, F.request())
    assert length(F.history(book)) == 1
  end

  test "late metadata refines once without changing immutable caller result or releasing debt" do
    request = F.request()
    caller = Outcome.unknown(request, :deadline_exceeded)
    fence = F.fence()
    correlation = %{call_id: F.id(), delivery_seq: "1", fence: fence}
    record = Attempt.evidence(request, nil, correlation, caller)
    terminal = Outcome.completed(request, 42)
    digest = :crypto.hash(:sha256, "canonical-fixture-terminal-42")
    assert {:refined, refined, metadata} = Attempt.refine(record, correlation, terminal, digest)
    assert caller.status == :unknown
    assert metadata.delivery_status == :unknown
    assert metadata.execution_status == :completed
    assert metadata.knowledge_revision == 1
    assert metadata.resource_safety == :quarantine
    refute Map.has_key?(refined, :value)
    assert {:duplicate, ^refined} = Attempt.refine(refined, correlation, terminal, digest)

    assert {:fault, :conflicting_terminal, ^refined} =
             Attempt.refine(
               refined,
               correlation,
               Outcome.completed(request, 43),
               :crypto.hash(:sha256, "canonical-fixture-terminal-43")
             )
  end

  test "stale correlation cannot refine; completed error remains completed" do
    request = F.request()
    correlation = %{call_id: F.id(), delivery_seq: "1", fence: F.fence()}

    record =
      Attempt.evidence(request, nil, correlation, Outcome.unknown(request, :connection_lost))

    terminal = Outcome.failed(request, Snakepit.Core.Error.new(:foreign_error))
    digest = :crypto.hash(:sha256, "bounded-foreign-error")

    assert {:ignored, ^record} =
             Attempt.refine(record, %{correlation | call_id: F.id()}, terminal, digest)

    assert {:refined, refined, _} = Attempt.refine(record, correlation, terminal, digest)
    assert refined.execution_status == :completed

    assert {:fault, :invalid_late_terminal, ^record} =
             Attempt.refine(record, correlation, %{terminal | attempt_id: F.id()}, digest)
  end
end
