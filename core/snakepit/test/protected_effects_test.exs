unless Code.ensure_loaded?(Snakepit.Test.GuestFixture),
  do: Code.require_file("support/guest_fixture.ex", __DIR__)

defmodule Snakepit.ProtectedEffectsTest do
  use ExUnit.Case, async: true
  alias Snakepit.Worker.{Endpoint, Guest, Observation}

  # Linked fixture owners can exit with the test process before on_exit runs.
  defp stop_if_running(pid) do
    GenServer.stop(pid)
  catch
    :exit, {:noproc, _} -> :ok
    :exit, {:normal, _} -> :ok
    :exit, {:shutdown, _} -> :ok
  end

  defmodule Carrier do
    @behaviour Snakepit.Carrier
    def open(observer, context) do
      resource =
        spawn(fn ->
          receive do
            {:close, caller} ->
              send(observer, {:carrier_retiring, self(), caller})

              receive do
                :retire -> :ok
              end
          end
        end)

      send(observer, {:carrier_preparing, self(), resource, context.deadline})

      receive do
        :prepared -> :ok
      end

      {:ok, %{resource: resource, observer: observer},
       {:inherited_bootstrap, %{local_bootstrap: :binary.copy(<<1>>, 80)}}}
    end

    def bind(state, _), do: {:ok, state, %{}}
    def send_frame(state, _), do: {:lost, state}
    def handle_info(_, _), do: :unmatched

    def close(state),
      do:
        (
          send(state.resource, {:close, self()})
          :ok
        )

    def retirement(state), do: state.resource
  end

  defmodule Custody do
    def begin(profile, _, _, _) do
      send(profile.observer, :unexpected_acquisition)
      {nil, []}
    end

    def terminate(_), do: :ok
  end

  defmodule UnobservedCarrier do
    @behaviour Snakepit.Carrier
    def open({observer, disposition}, _) do
      {:ok, socket} =
        :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: false])

      resource =
        spawn(fn ->
          receive do
            {:socket, socket} ->
              receive do
                :dispose -> :ok = :gen_tcp.close(socket)
              end
          end
        end)

      :ok = :gen_tcp.controlling_process(socket, resource)
      send(resource, {:socket, socket})
      send(observer, {:unobserved_carrier_entered, self(), resource})

      receive do
        :return_from_open -> :ok
      end

      if disposition == :raise, do: raise("private carrier callback failure"), else: :malformed
    end

    def bind(_, _), do: raise("unobserved carrier cannot bind")
    def send_frame(state, _), do: {:lost, state}
    def handle_info(_, _), do: :unmatched
    def close(_), do: :unresolved
  end

  test "an open exception or malformed result retains the acquired but unobserved carrier charge" do
    for disposition <- [:raise, :malformed] do
      profile =
        %{
          id: "unobserved-" <> Atom.to_string(disposition),
          release: String.duplicate("a", 64),
          digest: String.duplicate("b", 64),
          catalog: nil,
          observer: self(),
          channel: {:carrier, UnobservedCarrier, {self(), disposition}}
        }
        |> Snakepit.Test.GuestFixture.profile()

      {:ok, guest} = Guest.start_link(profile, Custody)
      Process.unlink(guest)
      assert_receive {:unobserved_carrier_entered, preparation, resource}, 1000

      on_exit(fn ->
        send(preparation, :return_from_open)
        monitor = Process.monitor(resource)
        send(resource, :dispose)

        receive do
          {:DOWN, ^monitor, :process, ^resource, _} -> :ok
        after
          1000 -> raise "original fixture socket still owns its resource"
        end

        stop_if_running(guest)
      end)

      settled = make_ref()

      trace = fn observer, event, _ ->
        case event do
          {:noreply, %{carrier_retirement: %{pid: ^preparation, result: :unresolved}}} ->
            send(observer, settled)

          _ ->
            :ok
        end

        observer
      end

      :ok = :sys.install(guest, {trace, self()})
      send(preparation, :return_from_open)
      assert_receive ^settled, 1000
      :sys.remove(guest, trace)
      assert Process.alive?(resource)
      assert %{resource: nil, result: :unresolved} = :sys.get_state(guest).carrier_retirement
      stop = make_ref()
      send(guest, {:"$gen_call", {self(), stop}, :stop})
      assert {:error, _} = Guest.context(guest)
      refute_received {^stop, _}
      refute_received :unexpected_acquisition
      monitor = Process.monitor(resource)
      send(resource, :dispose)
      assert_receive {:DOWN, ^monitor, :process, ^resource, :normal}, 1000
      # An unrelated resource DOWN cannot synthesize the missing original
      # callback receipt or discharge this exact retained obligation.
      assert %{result: :unresolved} = :sys.get_state(guest).carrier_retirement
      GenServer.stop(guest)
    end
  end

  test "carrier preparation and late retirement preserve protected progress and one acquisition" do
    profile =
      %{
        id: "prepared",
        release: String.duplicate("a", 64),
        digest: String.duplicate("b", 64),
        catalog: nil,
        observer: self(),
        channel: {:carrier, Carrier, self()}
      }
      |> Snakepit.Test.GuestFixture.profile()

    {:ok, guest} = Guest.start_link(profile, Custody)
    assert_receive {:carrier_preparing, preparation, resource, original_end}, 1000

    on_exit(fn ->
      send(preparation, :prepared)
      send(resource, :retire)
    end)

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

  test "blocked diagnostic callback has one charged worker and no notification queue" do
    observer = self()

    sink = fn event, _, metadata ->
      send(observer, {:diagnostic_entered, self(), event, metadata})

      receive do
        :release -> raise "diagnostic failure"
      end
    end

    {owner, monitor} =
      spawn_monitor(fn ->
        lane = Observation.prepare(sink)

        :ok =
          Observation.emit(lane, [:snakepit, :attempt, :evidence], %{}, %{
            request_id: "redacted",
            launch_secret: "must-never-leave-source"
          })

        assert %{accepted: 0, outstanding: 0, completed: 0} = Observation.snapshot(lane)

        {first, first_ref} =
          spawn_monitor(fn ->
            :ok =
              Observation.emit(lane, [:snakepit, :attempt, :evidence], %{}, %{
                request_id: "original"
              })
          end)

        receive do
          {:DOWN, ^first_ref, :process, ^first, :normal} -> :ok
        end

        receive do
          :progress ->
            for _ <- 1..32 do
              {restarted, ref} =
                spawn_monitor(fn ->
                  Observation.emit(
                    Observation.prepare(lane),
                    [:snakepit, :attempt, :evidence],
                    %{},
                    %{request_id: "dropped"}
                  )
                end)

              receive do
                {:DOWN, ^ref, :process, ^restarted, :normal} -> :ok
              end
            end

            assert Observation.prepare(fn _, _, _ -> send(observer, :replaced_sink) end) == nil
            send(observer, {:protected_progress, Observation.snapshot()})
        end

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:diagnostic_entered, worker, _, %{request_id: "original"}}, 1000

    on_exit(fn ->
      send(worker, :release)
      send(owner, :stop)
    end)

    send(owner, :progress)

    assert_receive {:protected_progress,
                    %{
                      capacity: 1,
                      workers: 1,
                      outstanding: 1,
                      accepted: 1,
                      dropped: 32,
                      completed: 0
                    }},
                   1000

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

        receive do
          :validated -> :ok
        end
      end

      {:ok, opts}
    end

    def connect(opts) do
      n = Agent.get_and_update(opts[:sequence], &{&1, &1 + 1})

      if n > 0 or opts[:hold_first] do
        send(opts[:observer], {:connecting, self(), n})

        receive do
          :connected -> :ok
        end
      end

      {:ok, Keyword.put(opts, :generation, n),
       %{
         worker_id: opts[:id],
         incarnation_id: "incarnation-#{n}",
         capabilities: %{
           "serial" => true,
           "resources" => true,
           "capability_schema" => "snakepit.capabilities/1",
           "operations" => %{"example" => true}
         }
       }}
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

  test "an arbitrary binding validator is charged outside control and cannot acquire after expiry" do
    registry = start_supervised!({Registry, keys: :unique, name: __MODULE__.ValidationRegistry})
    assert is_pid(registry)
    sequence = start_supervised!({Agent, fn -> 0 end})
    name = {:via, Registry, {__MODULE__.ValidationRegistry, make_ref()}}
    observer = self()

    starting =
      Task.async(fn ->
        result =
          Endpoint.start_link(
            id: "validation",
            authority_id: "host",
            name: name,
            start_timeout: 5000,
            binding: Binding,
            binding_options: [
              id: "validation",
              observer: observer,
              sequence: sequence,
              hold_validation: true
            ],
            admission_mode: :trusted_dynamic,
            admission_policy: fn _, _, _ -> {:error, :refused} end
          )

        if match?({:ok, _}, result), do: Process.unlink(elem(result, 1))
        result
      end)

    assert_receive {:validating, worker}, 1000
    endpoint = GenServer.whereis(name)

    on_exit(fn ->
      send(worker, :validated)
      stop_if_running(endpoint)
    end)

    assert %{eligibility: :starting, pending_effects: %{connect: 1}} = Endpoint.status(endpoint)
    %{connection_task: %{task: %{ref: ref}}} = :sys.get_state(endpoint)
    send(endpoint, {:connect_deadline, ref})
    assert {:ok, ^endpoint} = Task.await(starting, 1000)

    assert %{eligibility: :unavailable, pending_effects: %{connect: 1}} =
             Endpoint.status(endpoint)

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

    assert %{eligibility: :unavailable, pending_effects: %{connect: 0}} =
             Endpoint.status(endpoint)

    assert Agent.get(sequence, & &1) == 0
    refute_received {:connecting, _, _}
  end

  defp endpoint do
    sequence = start_supervised!({Agent, fn -> 0 end})

    start_supervised!(
      {Endpoint,
       id: "lifecycle",
       authority_id: "host",
       start_timeout: 1000,
       binding: Binding,
       binding_options: [id: "lifecycle", observer: self(), sequence: sequence],
       admission_mode: :trusted_dynamic,
       admission_policy: fn _, _, _ -> {:error, :refused} end}
    )
  end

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

    assert %{
             eligibility: :quarantined,
             pending_effects: %{close: 1},
             description: %{observed_seq: sequence}
           } = Endpoint.status(endpoint)

    assert {:error, %{code: :cleanup_pending}} = Endpoint.reconnect(endpoint)
    assert Process.alive?(task)
    send(task, :disconnected)
    await_publication(subscription, sequence, System.monotonic_time(:millisecond) + 1000)

    assert %{
             eligibility: :quarantined,
             pending_effects: %{close: 0},
             unresolved_cleanup_count: debt
           } = Endpoint.status(endpoint)

    assert debt > 0
  end

  test "startup expiry leaves one visible charged owner and late peer never becomes ready" do
    registry = start_supervised!({Registry, keys: :unique, name: __MODULE__.Registry})
    assert is_pid(registry)
    sequence = start_supervised!({Agent, fn -> 0 end})
    name = {:via, Registry, {__MODULE__.Registry, make_ref()}}
    observer = self()

    starting =
      Task.async(fn ->
        result =
          Endpoint.start_link(
            id: "startup",
            authority_id: "host",
            name: name,
            start_timeout: 5000,
            binding: Binding,
            binding_options: [
              id: "startup",
              observer: observer,
              sequence: sequence,
              hold_first: true
            ],
            admission_mode: :trusted_dynamic,
            admission_policy: fn _, _, _ -> {:error, :refused} end
          )

        if match?({:ok, _}, result), do: Process.unlink(elem(result, 1))
        result
      end)

    assert_receive {:connecting, task, 0}, 1000
    endpoint = GenServer.whereis(name)

    on_exit(fn ->
      send(task, :connected)
      send(task, :disconnected)
      stop_if_running(endpoint)
    end)

    assert {:ok, subscription, ^endpoint, %{readiness: :unready}} =
             Endpoint.subscribe(endpoint, self())

    assert %{
             eligibility: :starting,
             startup: %{deadline: original, expired: false},
             pending_effects: %{connect: 1}
           } = Endpoint.status(endpoint)

    request = %Snakepit.Core.Request{
      request_id: "unready",
      attempt_id: "unready-attempt",
      trace: %Snakepit.Core.Trace{trace_id: "origin", span_id: "span"},
      budget_ms: 1000,
      operation: %Snakepit.Core.Operation{namespace: "example", name: "echo", payload: nil}
    }

    assert %{status: :rejected, error: %{code: :target_unavailable}} =
             Endpoint.invoke(endpoint, request)

    %{connection_task: %{task: %{ref: ref}}} = :sys.get_state(endpoint)
    send(endpoint, {:connect_deadline, ref})
    assert {:ok, ^endpoint} = Task.await(starting, 1000)

    assert %{startup: %{deadline: ^original, expired: true}, pending_effects: %{connect: 1}} =
             Endpoint.status(endpoint)

    assert {:error, %{code: :connection_pending}} = Endpoint.reconnect(endpoint)
    assert Process.alive?(task)
    send(task, :connected)
    assert_receive {:disconnecting, ^task, 0}, 1000

    assert %{
             eligibility: :unavailable,
             pending_effects: %{connect: 1},
             description: %{observed_seq: revision}
           } = Endpoint.status(endpoint)

    send(task, :disconnected)
    await_publication(subscription, revision, System.monotonic_time(:millisecond) + 1000)

    assert %{
             eligibility: :unavailable,
             identity: %{incarnation_id: nil},
             pending_effects: %{connect: 0},
             startup: %{deadline: ^original, expired: true}
           } = Endpoint.status(endpoint)
  end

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

    on_exit(fn ->
      send(closing, :disconnected)
      send(candidate, :connected)
      send(candidate, :failed)
    end)

    %{connection_task: %{task: %{ref: ref}}} = :sys.get_state(endpoint)
    send(endpoint, {:connect_deadline, ref})
    assert {:error, %{code: :connection_expired}} = Task.await(reconnecting)
    assert %{pending_effects: %{connect: 1}} = Endpoint.status(endpoint)
    send(candidate, :connected)
    assert_receive {:disconnecting, ^candidate, 1}, 1000
    before = Endpoint.status(endpoint).description.observed_seq
    send(candidate, :failed)
    await_publication(subscription, before, System.monotonic_time(:millisecond) + 1000)

    assert %{pending_effects: %{connect: 0, disconnect: 1}, eligibility: :quarantined} =
             Endpoint.status(endpoint)

    assert {:error, %{code: :cleanup_pending}} = Endpoint.reconnect(endpoint)
    refute_received {:connecting, _, 2}
    %{disconnects: debt} = :sys.get_state(endpoint)
    assert [%{task: nil, connection: connection, result: :unresolved}] = Map.values(debt)
    assert connection[:generation] == 1
  end

  defmodule UnavailableBinding do
    @behaviour Snakepit.Core.Binding
    def connect(_), do: {:error, Snakepit.Core.Error.new(:fixture_not_connected)}

    def execute(_, _),
      do: {:error, :not_dispatched, Snakepit.Core.Error.new(:fixture_not_connected)}

    def disconnect(_), do: :ok
  end

  defmodule OpeningSocket do
    @behaviour Snakepit.Carrier
    def open({observer, disposal}, context) do
      {:ok, socket} =
        :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: false])

      resource =
        spawn(fn ->
          receive do
            {:socket, socket} ->
              receive do
                {:close, session} ->
                  send(observer, {:original_socket_retiring, self(), session})

                  receive do
                    :finish -> :ok
                  end

                  :ok = :gen_tcp.close(socket)
                  send(observer, {:original_socket_closed, self()})
              end
          end
        end)

      :ok = :gen_tcp.controlling_process(socket, resource)
      send(resource, {:socket, socket})
      send(observer, {:original_socket_opened, self(), resource, context.deadline})

      receive do
        :open_return -> :ok
      end

      {:ok, %{resource: resource, observer: observer, disposal: disposal}, :none}
    end

    def bind(state, _) do
      send(state.observer, :unexpected_original_bind)
      {:ok, state, %{}}
    end

    def send_frame(state, _), do: {:lost, state}
    def handle_info(_, _), do: :unmatched

    def close(state) do
      send(state.resource, {:close, self()})

      if state.disposal == :raise,
        do: raise("private original carrier close failure"),
        else: state.disposal
    end

    def retirement(state), do: state.resource
  end

  test "Endpoint death inside open retains original socket and refuses the same-scope successor until both owners retire" do
    generation_open_cut(:ok)
  end

  test "Endpoint death and actual Session DOWN cannot clear an unresolved original disposal" do
    for disposal <- [:unresolved, :raise], do: generation_open_cut(disposal)
  end

  defp generation_open_cut(disposal) do
    previous = Process.flag(:trap_exit, true)

    try do
      check_generation_open_cut(disposal)
    after
      Process.flag(:trap_exit, previous)
    end
  end

  defp check_generation_open_cut(disposal) do
    alias Snakepit.Worker.Endpoint.Connections
    id = "original-socket-" <> Atom.to_string(disposal)

    prepared =
      Endpoint.prepare_options(
        id: id,
        authority_id: "socket-host",
        binding: Snakepit.Binding.Guest
      )

    options =
      prepared
      |> Keyword.put(:binding, UnavailableBinding)
      |> Keyword.put(:binding_options, %{})
      |> Keyword.put(:admission_mode, :trusted_dynamic)
      |> Keyword.put(:admission_policy, fn _, _, _ -> {:error, :refused} end)

    {:ok, original} = Endpoint.start_link(options)
    Process.unlink(original)
    lane = prepared[:connection_owner]
    generation = :sys.get_state(original).connection_generation
    end_at = System.monotonic_time(:millisecond) + 10_000

    profile =
      Snakepit.Test.GuestFixture.profile(%{
        id: id,
        release: String.duplicate("a", 64),
        digest: String.duplicate("b", 64),
        catalog: nil
      })

    attached = %{
      profile: profile,
      authority_id: "socket-host",
      authority_epoch: "original-epoch",
      channel: {:carrier, OpeningSocket, {self(), disposal}},
      transport_config: %{}
    }

    assert {:ok, session} = Connections.open(generation, attached, end_at)
    assert_receive {:original_socket_opened, ^session, resource, ^end_at}, 1000
    original_ref = Process.monitor(original)
    session_ref = Process.monitor(session)
    resource_ref = Process.monitor(resource)

    on_exit(fn ->
      stop_if_running(original)
      send(session, :open_return)
      send(resource, :finish)
      original_session = Process.monitor(session)

      receive do
        {:DOWN, ^original_session, :process, ^session, _} -> :ok
      after
        2000 -> raise "original Session did not retire during fixture cleanup"
      end

      stop_if_running(lane.owner)
    end)

    settled = make_ref()

    trace = fn observer, event, _ ->
      case event do
        {:noreply, %{sessions: sessions, endpoint: endpoint}} ->
          cond do
            disposal == :ok and map_size(sessions) == 0 and endpoint == nil ->
              send(observer, settled)

            disposal != :ok and
                match?(%{down: {^session, _}, retired: {:unresolved, true}}, sessions[session]) ->
              send(observer, settled)

            true ->
              :ok
          end

        _ ->
          :ok
      end

      observer
    end

    :ok = :sys.install(lane.owner, {trace, self()})
    Process.exit(original, :kill)
    assert_receive {:DOWN, ^original_ref, :process, ^original, :killed}, 1000
    assert {:error, :original_connection_generation_unresolved} = Endpoint.start_link(options)
    assert %{capacity: 2, charged: 1} = Connections.snapshot(lane)
    assert Process.alive?(session) and Process.alive?(resource)
    send(session, :open_return)
    assert_receive {:original_socket_retiring, ^resource, ^session}, 1000
    assert {:error, :original_connection_generation_unresolved} = Endpoint.start_link(options)
    assert %{charged: 1} = Connections.snapshot(lane)
    refute_received {:DOWN, ^session_ref, :process, ^session, _}
    refute_received :unexpected_original_bind
    send(resource, :finish)
    assert_receive {:original_socket_closed, ^resource}, 1000
    assert_receive {:DOWN, ^resource_ref, :process, ^resource, :normal}, 1000
    assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}, 1000
    assert_receive ^settled, 1000
    :sys.remove(lane.owner, trace)

    if disposal == :ok do
      assert %{charged: 0, original_endpoint: nil} = Connections.snapshot(lane)
      assert {:ok, replacement} = Endpoint.start_link(options)
      assert replacement != original
      GenServer.stop(replacement)
    else
      assert %{charged: 1, unresolved: 1} = Connections.snapshot(lane)
      assert {:error, :original_connection_generation_unresolved} = Endpoint.start_link(options)
    end

    refute_received :unexpected_original_bind
  end

  defp await_publication(subscription, sequence, deadline) do
    receive do
      {:snakepit_eligibility, ^subscription, %{observed_seq: next}} when next > sequence ->
        :ok

      {:snakepit_eligibility, ^subscription, _} ->
        await_publication(subscription, sequence, deadline)
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        flunk("missing actual close-worker DOWN publication")
    end
  end

  test "attached startup requires the original host capability" do
    alias Snakepit.Worker.Endpoint
    options = [id: "attached", authority_id: "host", binding: Snakepit.Binding.Guest]
    assert {:error, %{code: :invalid_config}} = Endpoint.start_link(options)
    prepared = Endpoint.prepare_options(options)
    owner = prepared[:connection_owner]
    assert owner == Endpoint.prepare_options(prepared)[:connection_owner]
    changed = %{owner | scope: {"host", "different"}}
    deadline = System.monotonic_time(:millisecond) + 5_000

    assert {:error, :original_connection_generation_unresolved} =
             Endpoint.Connections.claim(changed, deadline)

    assert_raise ArgumentError, fn ->
      Endpoint.prepare_options(Keyword.put(prepared, :id, "different"))
    end
  end
end
