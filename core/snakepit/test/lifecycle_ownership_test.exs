defmodule Snakepit.LifecycleOwnershipTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Error, Principal}
  alias Snakepit.Worker.{Endpoint, Guest, Observation}

  defmodule Carrier do
    @behaviour Snakepit.Carrier
    def valid_spec?(pid), do: is_pid(pid)
    def open(observer, context) do
      send(observer, {:carrier_open_entered, self(), context.deadline})
      receive do :release_open -> :ok end
      {:ok, %{observer: observer}, {:inherited_bootstrap, %{}}}
    end
    def bind(state, facts) do
      send(state.observer, {:carrier_bound, self(), facts})
      {:ok, state, %{}}
    end
    def send_frame(state, _), do: {:accepted, state}
    def handle_info(_, _), do: :unmatched
    def close(state) do
      send(state.observer, {:carrier_close_entered, self()})
      receive do :release_close -> :ok end
    end
    def handle(_), do: self()
  end

  defmodule NoAcquisition do
    @behaviour Snakepit.Custody
    def begin(profile, _, _, _) do
      send(profile.observer, :unexpected_acquisition)
      raise "acquisition before readiness"
    end
    def command(_, _, _, _, _), do: raise("no acquired custody")
    def message(_, _), do: :unmatched
    def terminate(_), do: :ok
  end

  test "blocked carrier PREP preserves control and owns late preparation through actual close" do
    profile = Snakepit.Test.GuestFixture.profile(%{
      id: "blocked-carrier", observer: self(), channel: {:carrier, Carrier, self()},
      containment: :group, ttl: nil, catalog: nil, digest: String.duplicate("a", 64),
      release: String.duplicate("b", 64)})
    {:ok, guest} = Guest.start_link(profile, NoAcquisition)
    assert_receive {:carrier_open_entered, owner, original_end}
    monitor = Process.monitor(guest)
    assert {:error, %Error{code: :unavailable}} = Guest.context(guest)
    state = :sys.get_state(guest)
    assert state.state.startup_deadline == original_end
    send(guest, {:guest_timer, state.state.startup_timer})
    assert {:error, %Error{}} = Guest.await_ready(guest, 1000)
    stopped = Task.async(fn -> Guest.stop(guest) end)
    assert Process.alive?(owner)
    assert :sys.get_state(guest).carrier != nil
    refute_received :unexpected_acquisition
    send(owner, :release_open)
    assert_receive {:carrier_close_entered, ^owner}
    assert {:error, %Error{code: :unavailable}} = Guest.context(guest)
    assert :sys.get_state(guest).carrier != nil
    refute_received {:DOWN, ^monitor, :process, ^guest, _}
    refute_received :unexpected_acquisition
    send(owner, :release_close)
    assert {:error, %Error{}} = Task.await(stopped)
    assert_receive {:DOWN, ^monitor, :process, ^guest, :normal}
  end

  defmodule Binding do
    @behaviour Snakepit.Core.Binding
    def connect(opts) do
      if opts[:blocked_connect] do
        send(opts[:observer], {:connect_entered, self()})
        receive do :release_connect -> :ok end
      end
      {:ok, opts, %{worker_id: opts[:id], incarnation_id: opts[:incarnation],
        capabilities: %{"capability_schema" => "snakepit.capabilities/1", "operations" => %{"example" => true}}}}
    end
    def execute(_, _), do: raise("unexpected invocation")
    def disconnect(opts) do
      send(opts[:observer], {:disconnect_entered, self(), opts[:incarnation]})
      receive do :release_disconnect -> :ok end
    end
  end

  defp endpoint(name) do
    pid = start_supervised!({Endpoint, id: name, authority_id: "authority", binding: Binding,
      binding_options: [id: name, incarnation: "first", observer: self()],
      admission_mode: :trusted_dynamic, principal_resolver: fn _ -> Principal.local() end,
      admission_policy: fn _, _, _ -> {:error, Error.new(:admission_denied)} end}, id: name)
    assert :ok = Endpoint.await_ready(pid)
    pid
  end

  test "initial connection is charged before callback entry and cannot publish from a result alone" do
    pid = start_supervised!({Endpoint, id: "startup-owner", authority_id: "authority", binding: Binding,
      binding_options: [id: "startup-owner", incarnation: "late", observer: self(), blocked_connect: true],
      admission_mode: :trusted_dynamic, principal_resolver: fn _ -> Principal.local() end,
      admission_policy: fn _, _, _ -> {:error, Error.new(:admission_denied)} end})
    assert_receive {:connect_entered, connector}
    assert Endpoint.status(pid).eligibility == :starting
    assert Endpoint.status(pid).retained_callbacks.startup
    pending = :sys.get_state(pid).startup
    send(pid, {pending.task.ref, {:error, Error.new(:connection_failed)}})
    assert Endpoint.status(pid).retained_callbacks.startup
    assert Process.alive?(connector)
    assert {:ok, %{readiness: :unready}} = Endpoint.describe(pid)
    assert {:error, %{code: :cleanup_pending}} = Endpoint.reconnect(pid)
    waiter = Task.async(fn -> Endpoint.await_ready(pid) end)
    send(pid, {:startup_deadline, pending.token})
    assert {:error, %{code: :startup_expired}} = Task.await(waiter)
    assert Endpoint.status(pid).retained_callbacks.startup
    send(connector, :release_connect)
    assert_receive {:disconnect_entered, closer, "late"}
    assert Endpoint.status(pid).retained_callbacks.disconnect == 1
    assert Endpoint.status(pid).identity.incarnation_id == nil
    {:ok, token, ^pid, _} = Endpoint.subscribe(pid, self())
    send(closer, :release_disconnect)
    assert_receive {:snakepit_eligibility, ^token, _}
    refute Endpoint.status(pid).retained_callbacks.startup
    assert Endpoint.status(pid).retained_callbacks.disconnect == 0
    assert Endpoint.status(pid).eligibility == :unavailable
  end

  test "reconnect caller death keeps the original connector and closes its late peer" do
    endpoint = endpoint("dead-reconnect-caller")
    :sys.replace_state(endpoint, fn state ->
      %{state | eligibility: :drained, transport_state: :session_lost,
        binding_options: state.binding_options |> Keyword.put(:blocked_connect, true) |> Keyword.put(:incarnation, "orphan")}
    end)
    caller = spawn(fn -> Endpoint.reconnect(endpoint) end)
    assert_receive {:connect_entered, connector}
    monitor = Process.monitor(caller)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
    assert Process.alive?(connector)
    assert Endpoint.status(endpoint).retained_callbacks.reconnect
    send(connector, :release_connect)
    assert_receive {:disconnect_entered, closer, "orphan"}
    assert Endpoint.status(endpoint).identity.incarnation_id == "first"
    {:ok, token, ^endpoint, _} = Endpoint.subscribe(endpoint, self())
    send(closer, :release_disconnect)
    assert_receive {:snakepit_eligibility, ^token, _}
    assert Endpoint.status(endpoint).retained_callbacks.disconnect == 0
  end

  test "expired reconnect and disconnect results keep exact live callback charges" do
    endpoint = endpoint("reconnect-owner")
    {:ok, token, ^endpoint, initial} = Endpoint.subscribe(endpoint, self())
    :sys.replace_state(endpoint, fn state ->
      %{state | eligibility: :drained, transport_state: :session_lost,
        binding_options: state.binding_options |> Keyword.put(:blocked_connect, true) |> Keyword.put(:incarnation, "second")}
    end)
    caller = Task.async(fn -> Endpoint.reconnect(endpoint) end)
    assert_receive {:connect_entered, connector}
    assert Endpoint.status(endpoint).retained_callbacks.reconnect
    entry = :sys.get_state(endpoint).reconnecting
    send(endpoint, {:reconnect_deadline, entry.task.ref})
    assert {:error, %Error{code: :deadline_exceeded}} = Task.await(caller)
    assert Process.alive?(connector)
    assert {:error, %Error{code: :cleanup_pending}} = Endpoint.reconnect(endpoint)
    send(connector, :release_connect)
    assert_receive {:disconnect_entered, closer, "second"}
    assert Endpoint.status(endpoint).retained_callbacks.disconnect == 1
    {ref, close} = :sys.get_state(endpoint).disconnects |> Enum.at(0)
    assert close.task.pid == closer
    send(endpoint, {ref, :ok})
    assert Endpoint.status(endpoint).retained_callbacks.disconnect == 1
    assert Process.alive?(closer)
    send(closer, :release_disconnect)
    assert_receive {:snakepit_eligibility, ^token, snapshot}
    assert snapshot.observed_seq > initial.observed_seq
    assert Endpoint.status(endpoint).retained_callbacks.disconnect == 0
    assert Endpoint.status(endpoint).identity.incarnation_id == "first"
  end

  test "control-close timeout retains worker and a late result cannot reopen drain" do
    endpoint = endpoint("close-owner")
    assert :ok = Endpoint.drain(endpoint, scope_policy: :wait, timeout_ms: 5000)
    assert_receive {:disconnect_entered, closer, "first"}
    close = :sys.get_state(endpoint).control_close
    send(endpoint, {:close_deadline, close.task.ref})
    assert Endpoint.status(endpoint).eligibility == :quarantined
    assert Endpoint.status(endpoint).retained_callbacks.control_close
    send(endpoint, {close.task.ref, :ok})
    assert Endpoint.status(endpoint).retained_callbacks.control_close
    assert {:error, %Error{code: :cleanup_pending}} = Endpoint.reconnect(endpoint)
    {:ok, token, ^endpoint, initial} = Endpoint.subscribe(endpoint, self())
    send(closer, :release_disconnect)
    assert_receive {:snakepit_eligibility, ^token, snapshot}
    assert snapshot.observed_seq > initial.observed_seq
    status = Endpoint.status(endpoint)
    refute status.retained_callbacks.control_close
    assert status.eligibility == :quarantined
    assert status.unresolved_cleanup_count > 0
  end

  test "one diagnostic callback drops pressure and retirement waits for actual worker DOWN" do
    parent = self()
    observation = Observation.open(fn event, _, metadata ->
      send(parent, {:sink_entered, self(), event, metadata})
      receive do :release_sink -> :ok end
    end)
    event = [:snakepit, :endpoint, :settlement]
    assert :ok = Observation.emit(observation, event, %{}, %{request_id: "one"})
    assert_receive {:sink_entered, sink, ^event, %{request_id: "one"}}
    for _ <- 1..100, do: Observation.emit(observation, event, %{}, %{request_id: "dropped"})
    assert Observation.pending?(observation)
    assert {:message_queue_len, 0} = Process.info(sink, :message_queue_len)
    closer = Task.async(fn -> Observation.close(observation) end)
    assert Process.alive?(sink)
    send(sink, :release_sink)
    assert :ok = Task.await(closer)
    refute Process.alive?(sink)
    refute_received {:sink_entered, _, _, %{request_id: "dropped"}}
  end

  test "parent loss cannot replace blocked diagnostics beyond the shared VM capacity" do
    run_in_peer("diagnostic_account_history.exs", Snakepit.Test.DiagnosticAccountHistory)
  end

  test "Guest loss retains blocked carrier opening and closing across account restart" do
    run_in_peer("carrier_account_history.exs", Snakepit.Test.CarrierAccountHistory)
  end

  defp run_in_peer(fixture, module) do
    # Each history owns an independent VM. Fixed production capacities are
    # exercised in full while every ExUnit case remains async: true.
    paths = Enum.flat_map(:code.get_path(), fn path ->
      [~c"-pa", path |> List.to_string() |> Path.expand() |> String.to_charlist()]
    end)
    {:ok, peer, _node} = :peer.start_link(%{connection: :standard_io,
      args: [~c"+S", ~c"2:2", ~c"+A", ~c"2"] ++ paths, wait_boot: 30_000})
    monitor = Process.monitor(peer)
    try do
      assert {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:elixir])
      assert {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:ex_unit])
      :peer.call(peer, Code, :require_file, [Path.join(__DIR__, "support/guest_fixture.exs")])
      :peer.call(peer, Code, :require_file, [Path.join([__DIR__, "support", fixture])])
      assert :ok = :peer.call(peer, module, :run, [], 30_000)
    after
      :peer.stop(peer)
      assert_receive {:DOWN, ^monitor, :process, ^peer, _}, 5000
    end
  end

end
