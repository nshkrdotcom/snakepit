defmodule Foundation.RecoveryTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Frame, GuestSession, Outcome}
  alias Foundation.Support, as: F
  defp fixed do
    request = F.hello_packet()
    request = put_in(request, ["body", "session_grant", "mode"], "fixed")
    corpus = File.read!(Path.expand("../../../contracts/frame-vectors.json", __DIR__)) |> JSON.decode!()
    bytes = Enum.find(corpus["vectors"], &(&1["name"] == "hello_linked_reply"))["frame_hex"] |> Base.decode16!(case: :lower)
    {:ok, reply} = Frame.decode(bytes, linked: true)
    reply = put_in(reply, ["body", "session_grant", "mode"], "fixed")
    {request, reply}
  end
  @tag foundation_witness: "Q18.recovery.fixed"
  test "delayed Hello receipt uses first-send origin, never receipt time" do
    {request, reply} = fixed()
    assert {:ok, grant} = GuestSession.admit(reply, request, 100, 20_000, nil)
    assert grant.until == 30_100
    assert grant.hard == 86_400_100
    refute GuestSession.usable?(grant, 29_000, 30_000)
    assert {:error, _} = GuestSession.admit(reply, request, 100, 30_000, nil)
    assert {:error, _} = GuestSession.renew(grant, %{}, %{}, 20_000)
  end
  @tag foundation_witness: "Q18.recovery.no_adoption"
  test "same incarnation after uncertainty cannot be rebound as a healthy connection" do
    {endpoint, book} = F.endpoint()
    assert %Outcome{status: :unknown} = Snakepit.Worker.Endpoint.invoke(endpoint, F.request("drop"))
    assert {:error, %{code: :quiescence_unproven}} = Snakepit.Worker.Endpoint.reconnect(endpoint)
    assert Snakepit.Worker.Endpoint.status(endpoint).unresolved_cleanup_count == 1
    assert length(F.history(book)) == 1
  end
  @tag foundation_witness: "Q18.recovery.process"
  test "source SDK runners retain explicit real-process one-use witnesses" do
    # This assertion binds the coordinator's separate actual native-process SDK
    # commands to the declared source, rather than labeling this BEAM test a fork.
    python = File.read!(Path.expand("../../../python/tests/test_transport_deadlines.py", __DIR__))
    assert python =~ "test_inherited_sdk_lock_is_never_taken_before_pid_check"
    refute File.read!(Path.expand("../../../python/src/snakepit_guest/driver.py", __DIR__)) =~ "def reset("
    {request, reply} = fixed()
    assert {:ok, grant} = GuestSession.admit(reply, request, 0, 1, nil)
    refute GuestSession.usable?(grant, grant.until, grant.until + 1)
  end
end
