defmodule Snakepit.GRPC.SessionTest do
  use ExUnit.Case, async: true
  alias Snakepit.GRPC.Session

  test "Hello retries retain the first send origin and the exact claim" do
    observer = self()
    sequence = make_ref()
    frame = %Snakepit.Channel.Frame{protocol: 1, body: "one claim"}
    metadata = %{"authorization" => "test credential"}
    reply = %Snakepit.Channel.Frame{protocol: 1, body: "one live session"}
    send(observer, {sequence, {:error, %GRPC.RPCError{status: 14}}})
    send(observer, {sequence, {:error, %GRPC.RPCError{status: 4}}})
    send(observer, {sequence, {:ok, reply}})

    call = fn timeout ->
      send(observer, {:hello_attempt, sequence, frame, metadata, timeout})

      receive do
        {^sequence, result} -> result
      after
        1000 -> flunk("unexpected Hello retry")
      end
    end

    started = System.monotonic_time(:millisecond)
    assert {:ok, ^reply, ^started} = Session.hello_ready(call, started, started + 5000)

    for _ <- 1..3 do
      assert_receive {:hello_attempt, ^sequence, ^frame, ^metadata, timeout}
      assert timeout in 1..1000
    end

    refute_receive {:hello_attempt, ^sequence, _, _, _}, 0
  end

  test "Hello enforces the remaining connect budget and does not retry definitive refusal" do
    observer = self()
    now = System.monotonic_time(:millisecond)

    call = fn timeout ->
      send(observer, {:hello_timeout, timeout})
      {:error, %GRPC.RPCError{status: 16}}
    end

    assert {:error, %{code: :connect_timeout}} = Session.hello_ready(call, now - 1000, now)
    refute_receive {:hello_timeout, _}, 0

    started = System.monotonic_time(:millisecond)

    assert {:error, %GRPC.RPCError{status: 16}} =
             Session.hello_ready(call, started - 1000, started + 500)

    assert_receive {:hello_timeout, timeout}
    assert timeout in 1..500
    refute_receive {:hello_timeout, _}, 0
  end

  defp blocked_session do
    owner = self()
    token = make_ref()

    fence = %{
      "worker_id" => "worker",
      "incarnation_id" => "incarnation",
      "session_id" => "session"
    }

    {:ok, pid} = :proc_lib.start_link(__MODULE__, :init_blocked, [owner, token, fence])

    assert_receive {:renewal_blocked, worker}
    {pid, worker, token, fence}
  end

  def init_blocked(owner, token, fence) do
    {worker, monitor} =
      spawn_monitor(fn ->
        send(owner, {:renewal_blocked, self()})

        receive do
          :never -> :ok
        end
      end)

    now = System.monotonic_time(:millisecond)
    expiry = now + 100_000

    state = %{
      owner: owner,
      owner_monitor: Process.monitor(owner),
      config: %{max_frame_bytes: 8_388_608, session_ttl_ms: 3000},
      channel: nil,
      metadata: %{},
      hello: %{},
      fence: fence,
      expires_at: expiry,
      timer: nil,
      expiry_timer: Process.send_after(self(), {:lease_expired, expiry}, 100_000),
      lost: false,
      renewal_sequence: 1,
      renewal: %{
        token: token,
        pid: worker,
        monitor: monitor,
        started: now,
        fence: fence,
        sequence: 1
      }
    }

    :proc_lib.init_ack({:ok, self()})
    :gen_server.enter_loop(Session, [], state)
  end

  test "real Session actor serves checkout and close while renewal is blocked" do
    {pid, worker, _, _} = blocked_session()
    monitor = Process.monitor(worker)
    assert {:ok, _} = Session.checkout(pid, 100)
    assert :ok = Session.close(pid)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 1000
  end

  test "independent expiry cancels renewal, notifies once and ignores late success" do
    {pid, worker, token, fence} = blocked_session()
    monitor = Process.monitor(worker)
    state = :sys.get_state(pid)
    send(pid, {:lease_expired, state.expires_at})
    assert_receive {:snakepit_binding_event, ^pid, {:session_lost, ^fence}}
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}
    send(pid, {:renewed, token, :ok})
    assert {:error, %{code: :session_lost}} = Session.checkout(pid, 100)
    assert %{lost: true, renewal: nil, expires_at: expires} = :sys.get_state(pid)
    assert expires == state.expires_at
    refute_receive {:snakepit_binding_event, ^pid, _}, 0
    assert :ok = Session.close(pid)
  end

  test "renewal death loses one session and a stale expiry is inert" do
    {pid, worker, _, fence} = blocked_session()
    before = :sys.get_state(pid)
    send(pid, {:lease_expired, before.expires_at - 1})
    assert {:ok, _} = Session.checkout(pid, 100)
    Process.exit(worker, :kill)
    assert_receive {:snakepit_binding_event, ^pid, {:session_lost, ^fence}}
    assert {:error, %{code: :session_lost}} = Session.checkout(pid, 100)
    assert :ok = Session.close(pid)
  end
end
