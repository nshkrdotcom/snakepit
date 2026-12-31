defmodule Foundation.CleanupTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Attempt, GuestSession, Outcome}
  alias Foundation.Support, as: F
  @tag foundation_witness: "Q14.cleanup.truth"
  test "cleanup is a closed typed receipt, never arbitrary truthiness" do
    assert GuestSession.cleanup?(%{"state" => "complete"})
    for code <- ~w(finalizer_failed abort_failed handler_invalid handler_panic cleanup_unknown) do
      assert GuestSession.cleanup?(%{"state" => "unresolved", "reason_code" => code})
    end
    for value <- [nil, true, false, :ok, %{}, %{"state" => "complete", "detail" => "extra"},
      %{"state" => "unresolved", "reason_code" => "invented"}] do
      refute GuestSession.cleanup?(value)
    end
  end
  @tag foundation_witness: "Q14.cleanup.primary"
  test "known foreign exception remains completed across later transport cleanup failure" do
    request = F.request()
    {sent, _} = Attempt.step(Attempt.new(request), :dispatch)
    terminal = Outcome.failed(request, Snakepit.Core.Error.new(:foreign_error))
    {known, _} = Attempt.step(sent, {:reply, terminal})
    assert known.outcome.status == :completed
    assert {^known, []} = Attempt.step(known, {:fail, :cleanup_unconfirmed})
  end
  @tag foundation_witness: "Q14.cleanup.no_release"
  test "root exit or unconfirmed native cleanup cannot supply final retirement proof" do
    {endpoint, book} = F.endpoint()
    assert %{status: :unknown} = Snakepit.Worker.Endpoint.invoke(endpoint, F.request("drop"))
    assert_receive {:foundation_effect, _, _}
    assert_receive {:foundation_disconnect, _}
    assert Snakepit.Worker.Endpoint.status(endpoint).unresolved_cleanup_count >= 1
    assert length(F.history(book)) == 1
  end
end
