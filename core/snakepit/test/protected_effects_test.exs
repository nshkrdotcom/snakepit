unless Code.ensure_loaded?(Snakepit.Test.GuestFixture),
  do: Code.require_file("support/guest_fixture.exs", __DIR__)

defmodule Snakepit.ProtectedEffectsTest do
  use ExUnit.Case, async: true
  alias Snakepit.Worker.{Endpoint, Guest, Observation}

  defmodule Carrier do
    @behaviour Snakepit.Carrier
    def open(observer, context) do
      resource = spawn(fn ->
        receive do
          {:close, caller} ->
            send(observer, {:carrier_retiring, self(), caller})
            receive do :retire -> :ok end
        end
      end)
      send(observer, {:carrier_preparing, self(), resource, context.deadline})
      receive do :prepared -> :ok end
      {:ok, %{resource: resource, observer: observer},
        {:inherited_bootstrap, %{local_bootstrap: :binary.copy(<<1>>, 80)}}}
    end
    def bind(state, _), do: {:ok, state, %{}}
    def send_frame(state, _), do: {:lost, state}
    def handle_info(_, _), do: :unmatched
    def close(state), do: (send(state.resource, {:close, self()}); :ok)
    def retirement(state), do: state.resource
  end

  defmodule Custody do
    def begin(profile, _, _, _) do
      send(profile.observer, :unexpected_acquisition)
      {nil, []}
    end
    def terminate(_), do: :ok
  end

  @tag foundation_witness: "Q15.effects.preparation"
  test "carrier preparation and late retirement preserve protected progress and one acquisition" do
    profile = %{id: "prepared", release: String.duplicate("a", 64),
      digest: String.duplicate("b", 64), catalog: nil, observer: self(),
      channel: {:carrier, Carrier, self()}}
      |> Snakepit.Test.GuestFixture.profile()
    {:ok, guest} = Guest.start_link(profile, Custody)
    assert_receive {:carrier_preparing, preparation, resource, original_end}, 1000
    on_exit(fn -> send(preparation, :prepared); send(resource, :retire) end)
    assert is_integer(original_end)
    assert {:error, _} = Guest.context(guest)
    stop = make_ref()
    send(guest, {:"$gen_call", {self(), stop}, :stop})
    # A control read after the stop call proves the control owner still runs
    # while the readiness callback and its actual resource remain blocked.
    assert {:error, _} = Guest.context(guest)
    send(preparation, :prepared)
    assert_receive {:carrier_retiring, ^resource, retirement}, 1000
    assert Process.alive?(retirement)
    assert Process.alive?(resource)
    assert {:error, _} = Guest.context(guest)
    refute_received {^stop, _}
    refute_received :unexpected_acquisition
    resource_monitor = Process.monitor(resource)
    send(resource, :retire)
    assert_receive {:DOWN, ^resource_monitor, :process, ^resource, :normal}, 1000
    assert_receive {^stop, {:ok, %{cleanup: :not_started}}}, 1000
    refute_received :unexpected_acquisition
  end

  @tag foundation_witness: "Q15.effects.diagnostic"
  test "blocked diagnostic callback has one charged worker and no notification queue" do
    observer = self()
    sink = fn event, _, metadata ->
      send(observer, {:diagnostic_entered, self(), event, metadata})
      receive do :release -> raise "diagnostic failure" end
    end
    {owner, monitor} = spawn_monitor(fn ->
      lane = Observation.prepare(sink)
      :ok = Observation.emit(lane, [:snakepit, :attempt, :evidence], %{},
        %{request_id: "redacted", launch_secret: "must-never-leave-source"})
      assert %{accepted: 0, outstanding: 0, completed: 0} = Observation.snapshot(lane)
      {first, first_ref} = spawn_monitor(fn ->
        :ok = Observation.emit(lane, [:snakepit, :attempt, :evidence], %{}, %{request_id: "original"})
      end)
      receive do {:DOWN, ^first_ref, :process, ^first, :normal} -> :ok end
      receive do
        :progress ->
          for _ <- 1..32 do
            {restarted, ref} = spawn_monitor(fn ->
              Observation.emit(Observation.prepare(lane), [:snakepit, :attempt, :evidence], %{}, %{request_id: "dropped"})
            end)
            receive do {:DOWN, ^ref, :process, ^restarted, :normal} -> :ok end
          end
          assert Observation.prepare(fn _, _, _ -> send(observer, :replaced_sink) end) == nil
          send(observer, {:protected_progress, Observation.snapshot()})
      end
      receive do :stop -> :ok end
    end)
    assert_receive {:diagnostic_entered, worker, _, %{request_id: "original"}}, 1000
    on_exit(fn -> send(worker, :release); send(owner, :stop) end)
    send(owner, :progress)
    assert_receive {:protected_progress, %{capacity: 1, workers: 1, outstanding: 1,
      accepted: 1, dropped: 32, completed: 0}}, 1000
    worker_monitor = Process.monitor(worker)
    send(owner, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}, 1000
    assert Process.alive?(worker)
    refute_received {:DOWN, ^worker_monitor, :process, ^worker, _}
    send(worker, :release)
    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, :normal}, 1000
    refute_received {:diagnostic_entered, _, _, %{request_id: "dropped"}}
    refute_received :replaced_sink
    refute_received {:diagnostic_entered, _, _, %{request_id: "redacted"}}
  end

  defmodule Binding do
    @behaviour Snakepit.Core.Binding
    def validate_options(opts) do
      if opts[:hold_validation] do
        send(opts[:observer], {:validating, self()})
        receive do :validated -> :ok end
      end
      {:ok, opts}
    end
    def connect(opts) do
      n = Agent.get_and_update(opts[:sequence], &{&1, &1 + 1})
      if n > 0 or opts[:hold_first] do
        send(opts[:observer], {:connecting, self(), n})
        receive do :connected -> :ok end
      end
      {:ok, Keyword.put(opts, :generation, n), %{worker_id: opts[:id], incarnation_id: "incarnation-#{n}",
        capabilities: %{"serial" => true, "resources" => true,
          "capability_schema" => "snakepit.capabilities/1", "operations" => %{"example" => true}}}}
    end
    def execute(_, request), do: Snakepit.Core.Outcome.completed(request, nil)
    def disconnect(opts) do
      send(opts[:observer], {:disconnecting, self(), opts[:generation]})
      receive do
        :disconnected -> :ok
        :failed -> {:error, :unresolved}
      end
    end
  end

  @tag foundation_witness: "Q15.effects.startup_validation"
  test "an arbitrary binding validator is charged outside control and cannot acquire after expiry" do
    registry = start_supervised!({Registry, keys: :unique, name: __MODULE__.ValidationRegistry})
    assert is_pid(registry)
    sequence = start_supervised!({Agent, fn -> 0 end})
    name = {:via, Registry, {__MODULE__.ValidationRegistry, make_ref()}}
    observer = self()
    starting = Task.async(fn ->
      result = Endpoint.start_link(id: "validation", authority_id: "host", name: name,
        start_timeout: 5000, binding: Binding,
        binding_options: [id: "validation", observer: observer, sequence: sequence, hold_validation: true],
        admission_mode: :trusted_dynamic, admission_policy: fn _, _, _ -> {:error, :refused} end)
      if match?({:ok, _}, result), do: Process.unlink(elem(result, 1))
      result
    end)
    assert_receive {:validating, worker}, 1000
    endpoint = GenServer.whereis(name)
    on_exit(fn -> send(worker, :validated)
      if Process.alive?(endpoint), do: GenServer.stop(endpoint) end)
    assert %{eligibility: :starting, pending_effects: %{connect: 1}} = Endpoint.status(endpoint)
    %{connection_task: %{task: %{ref: ref}}} = :sys.get_state(endpoint)
    send(endpoint, {:connect_deadline, ref})
    assert {:ok, ^endpoint} = Task.await(starting, 1000)
    assert %{eligibility: :unavailable, pending_effects: %{connect: 1}} = Endpoint.status(endpoint)
    assert Process.alive?(worker)
    settled = make_ref()
    trace = fn parent, event, _ ->
      if match?({:noreply, %{connection_task: nil}}, event), do: send(parent, settled)
      parent
    end
    :ok = :sys.install(endpoint, {trace, self()})
    monitor = Process.monitor(worker)
    send(worker, :validated)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 1000
    assert_receive ^settled, 1000
    :sys.remove(endpoint, trace)
    assert %{eligibility: :unavailable, pending_effects: %{connect: 0}} = Endpoint.status(endpoint)
    assert Agent.get(sequence, & &1) == 0
    refute_received {:connecting, _, _}
  end

  defp endpoint do
    sequence = start_supervised!({Agent, fn -> 0 end})
    start_supervised!({Endpoint, id: "lifecycle", authority_id: "host", start_timeout: 1000,
      binding: Binding, binding_options: [id: "lifecycle", observer: self(), sequence: sequence],
      admission_mode: :trusted_dynamic, admission_policy: fn _, _, _ -> {:error, :refused} end})
  end

  @tag foundation_witness: "Q15.effects.close"
  test "control-close result and deadline never release a live close worker" do
    endpoint = endpoint()
    assert {:ok, subscription, ^endpoint, _} = Endpoint.subscribe(endpoint, self())
    assert :ok = Endpoint.drain(endpoint, timeout_ms: 5000)
    assert_receive {:disconnecting, task, 0}, 1000
    on_exit(fn -> send(task, :disconnected) end)
    %{control_close: %{task: %{ref: ref}}} = :sys.get_state(endpoint)
    # A result-shaped message while the real callback is still entered cannot
    # retire its task. The actual monitor signal remains the release event.
    send(endpoint, {ref, :ok})
    assert %{pending_effects: %{close: 1}} = Endpoint.status(endpoint)
    send(endpoint, {:close_deadline, ref})
    assert %{eligibility: :quarantined, pending_effects: %{close: 1},
      description: %{observed_seq: sequence}} = Endpoint.status(endpoint)
    assert {:error, %{code: :cleanup_pending}} = Endpoint.reconnect(endpoint)
    assert Process.alive?(task)
    send(task, :disconnected)
    await_publication(subscription, sequence, System.monotonic_time(:millisecond) + 1000)
    assert %{eligibility: :quarantined, pending_effects: %{close: 0},
      unresolved_cleanup_count: debt} = Endpoint.status(endpoint)
    assert debt > 0
  end

  @tag foundation_witness: "Q15.effects.startup"
  test "startup expiry leaves one visible charged owner and late peer never becomes ready" do
    registry = start_supervised!({Registry, keys: :unique, name: __MODULE__.Registry})
    assert is_pid(registry)
    sequence = start_supervised!({Agent, fn -> 0 end})
    name = {:via, Registry, {__MODULE__.Registry, make_ref()}}
    observer = self()
    starting = Task.async(fn ->
      result = Endpoint.start_link(id: "startup", authority_id: "host", name: name,
      start_timeout: 5000, binding: Binding,
      binding_options: [id: "startup", observer: observer, sequence: sequence, hold_first: true],
      admission_mode: :trusted_dynamic, admission_policy: fn _, _, _ -> {:error, :refused} end)
      if match?({:ok, _}, result), do: Process.unlink(elem(result, 1))
      result
    end)
    assert_receive {:connecting, task, 0}, 1000
    endpoint = GenServer.whereis(name)
    on_exit(fn -> send(task, :connected); send(task, :disconnected)
      if Process.alive?(endpoint), do: GenServer.stop(endpoint) end)
    assert {:ok, subscription, ^endpoint, %{readiness: :unready}} = Endpoint.subscribe(endpoint, self())
    assert %{eligibility: :starting, startup: %{deadline: original, expired: false},
      pending_effects: %{connect: 1}} = Endpoint.status(endpoint)
    request = %Snakepit.Core.Request{request_id: "unready", attempt_id: "unready-attempt",
      trace: %Snakepit.Core.Trace{trace_id: "origin", span_id: "span"}, budget_ms: 1000,
      operation: %Snakepit.Core.Operation{namespace: "example", name: "echo", payload: nil}}
    assert %{status: :rejected, error: %{code: :target_unavailable}} = Endpoint.invoke(endpoint, request)
    %{connection_task: %{task: %{ref: ref}}} = :sys.get_state(endpoint)
    send(endpoint, {:connect_deadline, ref})
    assert {:ok, ^endpoint} = Task.await(starting, 1000)
    assert %{startup: %{deadline: ^original, expired: true}, pending_effects: %{connect: 1}} = Endpoint.status(endpoint)
    assert {:error, %{code: :connection_pending}} = Endpoint.reconnect(endpoint)
    assert Process.alive?(task)
    send(task, :connected)
    assert_receive {:disconnecting, ^task, 0}, 1000
    assert %{eligibility: :unavailable, pending_effects: %{connect: 1},
      description: %{observed_seq: revision}} = Endpoint.status(endpoint)
    send(task, :disconnected)
    await_publication(subscription, revision, System.monotonic_time(:millisecond) + 1000)
    assert %{eligibility: :unavailable, identity: %{incarnation_id: nil},
      pending_effects: %{connect: 0}, startup: %{deadline: ^original, expired: true}} = Endpoint.status(endpoint)
  end

  @tag foundation_witness: "Q15.effects.reconnect"
  test "late reconnect disposal failure retains its candidate identity after actual task DOWN" do
    endpoint = endpoint()
    assert {:ok, subscription, ^endpoint, _} = Endpoint.subscribe(endpoint, self())
    assert :ok = Endpoint.drain(endpoint, timeout_ms: 5000)
    assert_receive {:disconnecting, closing, 0}, 1000
    %{control_close: %{task: %{ref: close_ref}}} = :sys.get_state(endpoint)
    send(endpoint, {:close_deadline, close_ref})
    before = Endpoint.status(endpoint).description.observed_seq
    send(closing, :disconnected)
    await_publication(subscription, before, System.monotonic_time(:millisecond) + 1000)
    reconnecting = Task.async(fn -> Endpoint.reconnect(endpoint) end)
    assert_receive {:connecting, candidate, 1}, 1000
    on_exit(fn -> send(closing, :disconnected); send(candidate, :connected); send(candidate, :failed) end)
    %{connection_task: %{task: %{ref: ref}}} = :sys.get_state(endpoint)
    send(endpoint, {:connect_deadline, ref})
    assert {:error, %{code: :connection_expired}} = Task.await(reconnecting)
    assert %{pending_effects: %{connect: 1}} = Endpoint.status(endpoint)
    send(candidate, :connected)
    assert_receive {:disconnecting, ^candidate, 1}, 1000
    before = Endpoint.status(endpoint).description.observed_seq
    send(candidate, :failed)
    await_publication(subscription, before, System.monotonic_time(:millisecond) + 1000)
    assert %{pending_effects: %{connect: 0, disconnect: 1}, eligibility: :quarantined} = Endpoint.status(endpoint)
    assert {:error, %{code: :cleanup_pending}} = Endpoint.reconnect(endpoint)
    refute_received {:connecting, _, 2}
    %{disconnects: debt} = :sys.get_state(endpoint)
    assert [%{task: nil, connection: connection, result: :unresolved}] = Map.values(debt)
    assert connection[:generation] == 1
  end

  defp await_publication(subscription, sequence, deadline) do
    receive do
      {:snakepit_eligibility, ^subscription, %{observed_seq: next}} when next > sequence -> :ok
      {:snakepit_eligibility, ^subscription, _} -> await_publication(subscription, sequence, deadline)
    after max(0, deadline - System.monotonic_time(:millisecond)) -> flunk("missing actual close-worker DOWN publication") end
  end
end
