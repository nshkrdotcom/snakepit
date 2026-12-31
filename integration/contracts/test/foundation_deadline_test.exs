defmodule Foundation.DeadlineTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Attempt, Authority, Outcome}
  alias Foundation.Support, as: F
  @tag foundation_witness: "Q13.deadline.original"
  test "supplied-time admission and publication consume the original end" do
    request = F.request()
    assert F.settle(request, {:reply, Outcome.completed(request, 7)}, 99, 100).status == :completed
    assert F.settle(request, {:reply, Outcome.completed(request, 7)}, 100, 100).status == :unknown
    refute Authority.confirm?(100, 100, true, true)
    refute Authority.confirm?(99, 100, true, false)
    assert Authority.confirm?(99, 100, true, true)
    {before, _} = Attempt.step(Attempt.new(request), :deadline)
    assert before.outcome.status == :rejected
  end
  @tag foundation_witness: "Q13.deadline.caller"
  test "caller death after actual effect retires admission without claiming target cessation" do
    {endpoint, book} = F.endpoint()
    {:ok, token, ^endpoint, _} = Snakepit.Worker.Endpoint.subscribe(endpoint, self())
    parent = self()
    request = F.request("park")
    {owner, monitor} = spawn_monitor(fn ->
      send(parent, {:unexpected_delivery, Snakepit.Worker.Endpoint.invoke(endpoint, request)})
    end)
    assert_receive {:foundation_effect, attempt, foreign}
    assert attempt == request.attempt_id
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}
    assert_receive {:snakepit_eligibility, ^token, %{admission: :quarantined}}
    assert Snakepit.Worker.Endpoint.status(endpoint).eligibility == :quarantined
    assert length(F.history(book)) == 1
    send(foreign, {:foundation_release, 9})
    refute_received {:unexpected_delivery, _}
  end
  @tag foundation_witness: "Q13.deadline.transport"
  test "accepted delivery and timeout have no cessation implication" do
    request = F.request()
    {sent, [:dispatch]} = Attempt.step(Attempt.new(request), :dispatch)
    {expired, _} = Attempt.step(sent, :deadline)
    assert expired.outcome.status == :unknown
    assert {^expired, []} = Attempt.step(expired, {:reply, Outcome.completed(request, 9)})
  end
end
