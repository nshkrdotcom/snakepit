defmodule Snakepit.CompositionTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Error, Operation, Outcome, Request, Trace}

  defp fixture_policy do
    fn request, authority, access ->
      alias Snakepit.Core.{Admission, Principal}

      approved =
        (access.dispatch.namespace == "fixture" and access.dispatch.name in ~w(echo hold lost)) or
          (access.dispatch.namespace == "snakepit.resource" and
             access.dispatch.name in ~w(open_scope close_scope release_handles))

      if access.principal == Principal.local() and approved do
        {:ok,
         %Admission.Evidence{
           authority: authority,
           deployment_id: "approved-fixture",
           bindings: %{},
           isolation: :external
         },
         %Admission.Grant{
           authority: authority,
           deployment_id: "approved-fixture",
           request: request,
           access: access
         }}
      else
        {:error, Snakepit.Core.Error.new(:admission_denied)}
      end
    end
  end

  defmodule Binding do
    @behaviour Snakepit.Core.Binding
    def connect(unavailable: true), do: {:error, Error.new(:connection_unavailable)}
    def connect(raise_on_start: true), do: raise(ArgumentError, "fixture start failure")

    def connect(opts) do
      {:ok, opts,
       %{
         worker_id: Keyword.fetch!(opts, :worker_id),
         incarnation_id: Keyword.fetch!(opts, :incarnation),
         capabilities: %{
           "serial" => true,
           "resources" => true,
           "capability_schema" => "snakepit.capabilities/1",
           "operations" => %{"fixture" => true, "snakepit.resource" => true}
         }
       }}
    end

    def execute(connection, request) do
      send(
        Keyword.fetch!(connection, :observer),
        {:dispatch, self(), Keyword.fetch!(connection, :worker_id), request}
      )

      case request.operation.name do
        "hold" ->
          receive do
            :complete -> Outcome.completed(request, "done")
          end

        "lost" ->
          {:error, :possibly_dispatched, Error.new(:connection_lost)}

        _ ->
          Outcome.completed(request, request.operation.payload)
      end
    end

    def disconnect(_), do: :ok
  end

  defmodule RecoveryStore do
    # Composition fixture: verifies inventory is configured independently of desired workers.
    def reconcile(opts) do
      send(Keyword.fetch!(opts, :observer), :reconciled_retained_store)
      :ok
    end

    def persist_intent(_, _), do: {:error, Error.new(:fixture_custody_failure)}
  end

  defmodule HeldStore do
    def reconcile(opts) do
      send(opts[:observer], {:reconciliation_entered, self()})

      receive do
        :reconciled -> :ok
      end
    end

    def persist_intent(_, opts) do
      send(opts[:observer], :unexpected_held_store_acquisition)
      {:error, Error.new(:blocked_store)}
    end
  end

  defmodule HeldLaunchStore do
    import Kernel, except: [inspect: 2]

    def reconcile(opts) do
      send(opts[:observer], :held_launch_store_reconciled)
      :ok
    end

    def persist_intent(intent, opts) do
      Agent.update(opts[:store], &Map.put(&1, :intent, intent))
      :ok
    end

    def inspect(_, opts), do: Agent.get(opts[:store], &{:ok, &1.workload})

    def launch(_, opts) do
      receipt = %{original_scope: "held-native-scope"}
      Agent.update(opts[:store], &Map.put(&1, :workload, {:present, receipt}))
      send(opts[:observer], {:held_launch_entered, self()})

      receive do
        :launch_returned -> {:ok, receipt}
      end
    end

    def reclaim(_, _, _, opts) do
      send(opts[:observer], :unexpected_cross_lane_reclaim)
      {:error, Error.new(:original_scope_unresolved)}
    end
  end

  defmodule OpeningSocket do
    @behaviour Snakepit.Carrier
    def open(observer, context) do
      {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])

      resource =
        spawn(fn ->
          receive do
            {:socket, socket} ->
              receive do
                {:close, session} ->
                  send(observer, {:topology_socket_retiring, self(), session})

                  receive do
                    :finish -> :ok
                  end

                  :ok = :gen_tcp.close(socket)
              end
          end
        end)

      :ok = :gen_tcp.controlling_process(socket, resource)
      send(resource, {:socket, socket})
      send(observer, {:topology_socket_opened, self(), resource, context.deadline})

      receive do
        :open_return -> :ok
      end

      {:ok, %{resource: resource, observer: observer}, :none}
    end

    def bind(state, _) do
      send(state.observer, :unexpected_topology_bind)
      {:ok, state, %{}}
    end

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

  defp request(name, payload \\ nil) do
    id = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)

    %Request{
      request_id: id,
      attempt_id: id,
      budget_ms: 2_000,
      trace: %Trace{trace_id: "end-to-end-trace", span_id: "caller-span"},
      operation: %Operation{namespace: "fixture", name: name, payload: payload}
    }
  end

  defp start_runtime(pools \\ []) do
    workers =
      for id <- ["a", "b"],
          do: [
            id: id,
            admission_mode: :trusted_dynamic,
            admission_policy: fixture_policy(),
            binding: Binding,
            binding_options: [worker_id: id, incarnation: id <> "-guest", observer: self()]
          ]

    start_supervised!({Snakepit.Runtime, authority_id: "host", workers: workers, pools: pools})
  end

  test "two independent direct endpoints execute with no pool started" do
    start_runtime()
    one = Snakepit.worker("a", authority_id: "host")
    two = Snakepit.worker("b", authority_id: "host")
    assert %Outcome{status: :completed, value: 42} = Snakepit.invoke(one, request("echo", 42))
    assert %Outcome{status: :completed, value: 43} = Snakepit.invoke(two, request("echo", 43))
    assert Registry.lookup(Snakepit.Registry, {"host", :pool, "default"}) == []
    assert_receive {:dispatch, _, "a", %{trace: %{trace_id: "end-to-end-trace"}}}
    assert_receive {:dispatch, _, "b", %{trace: %{trace_id: "end-to-end-trace"}}}
  end

  test "same invocation reaches a selectable pool and direct endpoint" do
    start_runtime([
      [id: "fast", workers: ["a"], max_queue: 0],
      [id: "batch", workers: ["b"], max_queue: 8]
    ])

    for target <- [
          Snakepit.worker("a", authority_id: "host"),
          Snakepit.pool("fast", authority_id: "host"),
          Snakepit.pool("batch", authority_id: "host")
        ] do
      assert %Outcome{status: :completed, value: "value"} =
               Snakepit.invoke(target, request("echo", "value"))
    end

    [{fast, _}] = Registry.lookup(Snakepit.Registry, {"host", :pool, "fast"})
    [{batch, _}] = Registry.lookup(Snakepit.Registry, {"host", :pool, "batch"})
    assert %{max_queue: 0} = Snakepit.Pool.status(fast)
    assert %{max_queue: 8} = Snakepit.Pool.status(batch)
    Process.exit(fast, :kill)
    assert Process.alive?(batch)

    assert %Outcome{status: :completed} =
             Snakepit.invoke(Snakepit.worker("a", authority_id: "host"), request("echo"))

    assert %Outcome{status: :completed} =
             Snakepit.invoke(Snakepit.pool("batch", authority_id: "host"), request("echo"))
  end

  test "optional node selects authority placement, never the guest socket" do
    start_runtime()
    remote_owner = Snakepit.worker("a", authority_id: "host", node: "another-elixir-owner")

    assert %Outcome{status: :rejected, error: %{code: :unsupported_placement}} =
             Snakepit.invoke(remote_owner, request("echo"))

    refute_receive {:dispatch, _, _, _}, 0
  end

  test "an unavailable configured endpoint does not prevent a healthy sibling" do
    start_supervised!(
      {Snakepit.Runtime,
       authority_id: "host",
       workers: [
         [
           id: "offline",
           admission_mode: :trusted_dynamic,
           admission_policy: fixture_policy(),
           binding: Binding,
           binding_options: [unavailable: true]
         ],
         [
           id: "broken",
           admission_mode: :trusted_dynamic,
           admission_policy: fixture_policy(),
           binding: Binding,
           binding_options: [raise_on_start: true]
         ],
         [
           id: "healthy",
           admission_mode: :trusted_dynamic,
           admission_policy: fixture_policy(),
           binding: Binding,
           binding_options: [worker_id: "healthy", incarnation: "g", observer: self()]
         ]
       ]}
    )

    assert %{eligibility: :unavailable} =
             Snakepit.status(Snakepit.worker("offline", authority_id: "host"))

    assert %{eligibility: :unavailable} =
             Snakepit.status(Snakepit.worker("broken", authority_id: "host"))

    assert %Outcome{status: :completed} =
             Snakepit.invoke(Snakepit.worker("healthy", authority_id: "host"), request("echo"))
  end

  test "unknown attached outcome neither claims completion nor calls an OS terminator" do
    start_runtime()
    target = Snakepit.worker("a", authority_id: "host")

    assert %Outcome{status: :unknown, trace: %{trace_id: "end-to-end-trace"}} =
             Snakepit.invoke(target, request("lost"))

    assert %Outcome{status: :rejected} = Snakepit.invoke(target, request("echo"))
  end

  test "a retained lifecycle store is reconciled after its last desired worker is removed" do
    start_supervised!(
      {Snakepit.Runtime,
       authority_id: "host",
       workers: [],
       pools: [],
       lifecycle_stores: [
         [id: "retained", provider: RecoveryStore, provider_options: [observer: self()]]
       ]}
    )

    assert_receive :reconciled_retained_store

    assert Supervisor.which_children({:via, Registry, {Snakepit.Registry, :runtime_children}}) ==
             []
  end

  test "Registry and boot loss each retire the exact old tree before one new composition" do
    registry = __MODULE__.RestartRegistry

    start_supervised!(
      {Snakepit.Runtime,
       name: __MODULE__.RestartRuntime,
       registry: registry,
       authority_id: "restart-host",
       workers: [
         [
           id: "one",
           admission_mode: :trusted_dynamic,
           admission_policy: fixture_policy(),
           binding: Binding,
           binding_options: [worker_id: "one", incarnation: "one-guest", observer: self()]
         ]
       ],
       lifecycle_stores: [
         [id: "retained", provider: RecoveryStore, provider_options: [observer: self()]]
       ]}
    )

    assert_receive :reconciled_retained_store

    for lost_role <- [:registry, :boot] do
      old_boot = GenServer.whereis({:via, Registry, {registry, :runtime_boot}})
      old_tree = GenServer.whereis({:via, Registry, {registry, :runtime_children}})
      boot_down = Process.monitor(old_boot)
      tree_down = Process.monitor(old_tree)

      Process.exit(
        if(lost_role == :registry, do: Process.whereis(registry), else: old_boot),
        :kill
      )

      assert_receive {:DOWN, ^boot_down, :process, ^old_boot, _}, 1000
      assert_receive {:DOWN, ^tree_down, :process, ^old_tree, _}, 1000
      assert_receive :reconciled_retained_store, 1000
      new_boot = GenServer.whereis({:via, Registry, {registry, :runtime_boot}})
      assert is_pid(new_boot) and new_boot != old_boot
      root = await_boot(new_boot).runtime
      new_tree = GenServer.whereis({:via, Registry, {registry, :runtime_children}})
      assert is_pid(new_tree) and new_tree != old_tree

      assert [{Snakepit.Runtime.Children, ^new_tree, :supervisor, _}] =
               Enum.filter(
                 Supervisor.which_children(root),
                 &(elem(&1, 0) == Snakepit.Runtime.Children)
               )

      assert %{composition: %{phase: :running, live: false}, composition_charged: false} =
               Snakepit.Runtime.status(registry: registry)

      value = Atom.to_string(lost_role)

      assert %Outcome{status: :completed, value: ^value} =
               Snakepit.Executor.invoke(
                 Snakepit.worker("one", authority_id: "restart-host"),
                 request("echo", value),
                 runtime: Snakepit.Runtime.ref(registry: registry, authority_id: "restart-host")
               )
    end
  end

  test "blocked store reconciliation retains its original worker while independent topology becomes available" do
    registry = __MODULE__.HeldRegistry
    observer = self()

    worker = fn id ->
      [
        id: id,
        admission_mode: :trusted_dynamic,
        admission_policy: fixture_policy(),
        binding: Binding,
        binding_options: [worker_id: id, incarnation: id <> "-guest", observer: observer]
      ]
    end

    options = [
      name: __MODULE__.HeldRuntime,
      registry: registry,
      authority_id: "held-host",
      workers: [
        worker.("independent"),
        Keyword.put(worker.("blocked"), :lifecycle, store: "held", intent: %{id: "held-intent"})
      ],
      pools: [],
      lifecycle_stores: [
        [
          id: "held",
          provider: HeldStore,
          provider_options: [observer: observer],
          start_timeout: 5000
        ]
      ]
    ]

    options = Snakepit.Runtime.prepare_options(options)

    starting =
      Task.async(fn ->
        result = Snakepit.Runtime.start_link(options)
        if match?({:ok, _}, result), do: Process.unlink(elem(result, 1))
        result
      end)

    assert_receive {:reconciliation_entered, effect}, 1000
    boot = GenServer.whereis({:via, Registry, {registry, :runtime_boot}})
    root = Process.whereis(__MODULE__.HeldRuntime)

    on_exit(fn ->
      send(effect, :reconciled)
      if Process.alive?(root), do: Supervisor.stop(root)
    end)

    assert %{
             stores: %{
               "held" => %{state: :pending, live: true, charged: true, deadline: original}
             },
             effect_capacity: 2
           } = Snakepit.Runtime.status(registry: registry)

    %{stores: %{"held" => %{token: token}}} = :sys.get_state(boot)
    send(boot, {:store_deadline, token})
    assert {:ok, ^root} = Task.await(starting, 1000)

    assert %{
             stores: %{
               "held" => %{
                 state: :blocked,
                 live: true,
                 charged: true,
                 expired: true,
                 deadline: ^original
               }
             }
           } = Snakepit.Runtime.status(registry: registry)

    assert Process.alive?(effect)
    refute_received :unexpected_held_store_acquisition
    target = Snakepit.worker("independent", authority_id: "held-host")

    assert %Outcome{status: :completed, value: "alive"} =
             Snakepit.Executor.invoke(target, request("echo", "alive"),
               runtime: Snakepit.Runtime.ref(registry: registry, authority_id: "held-host")
             )

    assert Registry.lookup(registry, {"held-host", :worker, "blocked"}) == []
    ref = make_ref()

    trace = fn parent, event, _ ->
      case event do
        {:noreply, %{stores: %{"held" => %{live: false}}}} -> send(parent, ref)
        _ -> :ok
      end

      parent
    end

    :ok = :sys.install(boot, {trace, self()})
    monitor = Process.monitor(effect)
    send(effect, :reconciled)
    assert_receive {:DOWN, ^monitor, :process, ^effect, :normal}, 1000
    assert_receive ^ref, 1000
    :sys.remove(boot, trace)

    assert %{
             stores: %{
               "held" => %{
                 state: :blocked,
                 live: false,
                 charged: false,
                 expired: true,
                 deadline: ^original
               }
             }
           } = Snakepit.Runtime.status(registry: registry)

    assert Registry.lookup(registry, {"held-host", :worker, "blocked"}) == []
    refute_received :unexpected_held_store_acquisition
  end

  test "root replacement reuses the original held store slot instead of creating another callback" do
    registry = __MODULE__.RootRestartRegistry
    observer = self()

    options = [
      name: __MODULE__.RootRestartRuntime,
      registry: registry,
      authority_id: "root-restart",
      workers: [],
      pools: [],
      lifecycle_stores: [
        [
          id: "held",
          provider: HeldStore,
          provider_options: [observer: observer],
          start_timeout: 5000
        ]
      ]
    ]

    child = Snakepit.Runtime.child_spec(options)

    starting =
      Task.async(fn ->
        result = Supervisor.start_link([child], strategy: :one_for_one)
        if match?({:ok, _}, result), do: Process.unlink(elem(result, 1))
        result
      end)

    assert_receive {:reconciliation_entered, original_worker}, 1000
    old_boot = GenServer.whereis({:via, Registry, {registry, :runtime_boot}})
    %{stores: %{"held" => %{token: token, lane: lane}}} = :sys.get_state(old_boot)
    send(old_boot, {:store_deadline, token})
    {:ok, supervisor} = Task.await(starting, 1000)

    on_exit(fn ->
      send(original_worker, :reconciled)
      if Process.alive?(supervisor), do: Supervisor.stop(supervisor)
    end)

    [{id, old_root, :supervisor, _}] = Supervisor.which_children(supervisor)
    monitor = Process.monitor(old_root)
    assert :ok = Supervisor.terminate_child(supervisor, id)
    assert_receive {:DOWN, ^monitor, :process, ^old_root, _}, 1000
    assert Process.alive?(original_worker)
    assert {:ok, new_root} = Supervisor.restart_child(supervisor, id)
    assert new_root != old_root
    new_boot = GenServer.whereis({:via, Registry, {registry, :runtime_boot}})
    assert :sys.get_state(new_boot).stores["held"].lane == lane

    assert %{
             stores: %{
               "held" => %{
                 state: :blocked,
                 reason: :old_effect_pending,
                 live: false,
                 charged: true
               }
             }
           } = Snakepit.Runtime.status(registry: registry)

    refute_received {:reconciliation_entered, _}
    {Snakepit.Worker.Lifecycle.Effects, owner, _} = lane
    :erlang.trace(owner, true, [:send, {:tracer, self()}])
    worker_monitor = Process.monitor(original_worker)
    send(original_worker, :reconciled)
    assert_receive {:DOWN, ^worker_monitor, :process, ^original_worker, :normal}, 1000

    assert_receive {:trace, ^owner, :send_to_non_existing_process,
                    {:lifecycle_effect_complete, ^token, ^original_worker, :normal,
                     {:error, :reconciliation_admission_closed}}, ^old_boot},
                   1000

    :erlang.trace(owner, false, [:send])

    assert %{stores: %{"held" => %{state: :blocked, charged: false}}} =
             Snakepit.Runtime.status(registry: registry)

    refute_received {:reconciliation_entered, _}
  end

  test "a new root cannot reconcile a store while its old launch callback is still entered" do
    registry = __MODULE__.LaunchRestartRegistry
    store = start_supervised!({Agent, fn -> %{workload: :absent} end})

    options = [
      name: __MODULE__.LaunchRestartRuntime,
      registry: registry,
      authority_id: "launch-restart",
      workers: [
        [
          id: "owned",
          admission_mode: :trusted_dynamic,
          admission_policy: fixture_policy(),
          binding: Binding,
          binding_options: [worker_id: "owned", incarnation: "owned-guest", observer: self()],
          lifecycle: [
            store: "held",
            intent: %{id: "original-intent"},
            start_timeout: 5000
          ]
        ]
      ],
      lifecycle_stores: [
        [
          id: "held",
          provider: HeldLaunchStore,
          shutdown_timeout_ms: 10,
          provider_options: [observer: self(), store: store],
          start_timeout: 5000
        ]
      ]
    ]

    child = Snakepit.Runtime.child_spec(options)

    starting =
      Task.async(fn ->
        result = Supervisor.start_link([child], strategy: :one_for_one)
        if match?({:ok, _}, result), do: Process.unlink(elem(result, 1))
        result
      end)

    assert_receive :held_launch_store_reconciled, 1000
    assert_receive {:held_launch_entered, original_worker}, 1000

    lifecycle =
      GenServer.whereis({:via, Registry, {registry, {"launch-restart", :custodian, "owned"}}})

    %{task: %{token: token}, effect_owner: lane} = :sys.get_state(lifecycle)
    send(lifecycle, {:effect_deadline, token})
    {:ok, supervisor} = Task.await(starting, 1000)

    on_exit(fn ->
      send(original_worker, :launch_returned)
      if Process.alive?(supervisor), do: Supervisor.stop(supervisor)
    end)

    [{id, old_root, :supervisor, _}] = Supervisor.which_children(supervisor)
    old_down = Process.monitor(old_root)
    assert :ok = Supervisor.terminate_child(supervisor, id)
    assert_receive {:DOWN, ^old_down, :process, ^old_root, _}, 1000
    assert Process.alive?(original_worker)
    assert {:ok, _new_root} = Supervisor.restart_child(supervisor, id)

    assert %{
             stores: %{
               "held" => %{
                 state: :blocked,
                 reason: :original_lifecycle_effect_pending,
                 original_lifecycle_pending: 1,
                 live: false
               }
             }
           } = Snakepit.Runtime.status(registry: registry)

    refute_received :held_launch_store_reconciled
    refute_received :unexpected_cross_lane_reclaim
    {Snakepit.Worker.Lifecycle.Effects, owner, _} = lane
    :erlang.trace(owner, true, [:send, {:tracer, self()}])
    worker_down = Process.monitor(original_worker)
    send(original_worker, :launch_returned)
    assert_receive {:DOWN, ^worker_down, :process, ^original_worker, :normal}, 1000

    assert_receive {:trace, ^owner, :send_to_non_existing_process,
                    {:lifecycle_effect_complete, ^token, ^original_worker, :normal, _},
                    ^lifecycle},
                   1000

    :erlang.trace(owner, false, [:send])

    assert %{stores: %{"held" => %{state: :blocked, original_lifecycle_pending: 0}}} =
             Snakepit.Runtime.status(registry: registry)

    assert Agent.get(store, & &1.workload) == {:present, %{original_scope: "held-native-scope"}}
    refute_received :held_launch_store_reconciled
    refute_received :unexpected_cross_lane_reclaim
  end

  test "root Registry and boot replacements keep the original attached Session charge while a sibling progresses" do
    alias Snakepit.Worker.Endpoint
    alias Snakepit.Worker.Endpoint.Connections
    registry = __MODULE__.ConnectionRegistry
    authority = "connection-restart"

    prepared =
      Endpoint.prepare_options(
        id: "guarded",
        authority_id: authority,
        binding: Snakepit.Binding.Guest
      )

    lane = prepared[:connection_owner]

    guarded =
      prepared
      |> Keyword.put(:binding, Binding)
      |> Keyword.put(:binding_options,
        worker_id: "guarded",
        incarnation: "first",
        observer: self()
      )
      |> Keyword.put(:admission_mode, :trusted_dynamic)
      |> Keyword.put(:admission_policy, fixture_policy())

    sibling = [
      id: "sibling",
      binding: Binding,
      admission_mode: :trusted_dynamic,
      admission_policy: fixture_policy(),
      binding_options: [worker_id: "sibling", incarnation: "sibling-first", observer: self()]
    ]

    child =
      Snakepit.Runtime.child_spec(
        name: __MODULE__.ConnectionRuntime,
        registry: registry,
        authority_id: authority,
        workers: [guarded, sibling],
        lifecycle_stores: [
          [id: "observed", provider: RecoveryStore, provider_options: [observer: self()]]
        ]
      )

    {:ok, supervisor} = Supervisor.start_link([child], strategy: :one_for_one)
    Process.unlink(supervisor)
    assert_receive :reconciled_retained_store, 1000
    original = GenServer.whereis({:via, Registry, {registry, {authority, :worker, "guarded"}}})
    generation = :sys.get_state(original).connection_generation
    ending = System.monotonic_time(:millisecond) + 15_000

    profile = %{
      id: "guarded",
      release: String.duplicate("a", 64),
      digest: String.duplicate("b", 64),
      principal: %{
        "kind" => "local_host",
        "subject" => "application",
        "tenant" => nil,
        "delegation_id" => nil
      },
      handler: %{
        "allowed_access_profiles" => ["contract_bound"],
        "capabilities" => %{"copied" => true, "serial" => true, "scoped_buffer" => true},
        "supported_limits" => Snakepit.Core.GuestMessage.limits(),
        "configured_hard_ms" => 20_000,
        "session_principal_policy_ref" => "fixture-policy"
      }
    }

    attached = %{
      profile: profile,
      authority_id: authority,
      authority_epoch: "original-epoch",
      channel: {:carrier, OpeningSocket, self()},
      transport_config: %{}
    }

    assert {:ok, session} = Connections.open(generation, attached, ending)
    assert_receive {:topology_socket_opened, ^session, resource, ^ending}, 1000
    session_down = Process.monitor(session)
    resource_down = Process.monitor(resource)

    on_exit(fn ->
      send(session, :open_return)
      send(resource, :finish)
      if Process.alive?(supervisor), do: Supervisor.stop(supervisor)
      ref = Process.monitor(session)

      receive do
        {:DOWN, ^ref, :process, ^session, _} -> :ok
      after
        2000 -> raise "original topology Session did not retire"
      end
    end)

    for lost <- [:root, :registry, :boot] do
      old_boot = GenServer.whereis({:via, Registry, {registry, :runtime_boot}})
      old_tree = GenServer.whereis({:via, Registry, {registry, :runtime_children}})
      boot_down = Process.monitor(old_boot)
      tree_down = Process.monitor(old_tree)

      case lost do
        :root ->
          [{id, old_root, :supervisor, _}] = Supervisor.which_children(supervisor)
          root_down = Process.monitor(old_root)
          :ok = Supervisor.terminate_child(supervisor, id)
          assert_receive {:DOWN, ^root_down, :process, ^old_root, _}, 1000
          assert {:ok, _new_root} = Supervisor.restart_child(supervisor, id)

        :registry ->
          Process.exit(Process.whereis(registry), :kill)

        :boot ->
          Process.exit(old_boot, :kill)
      end

      assert_receive {:DOWN, ^boot_down, :process, ^old_boot, _}, 1000
      assert_receive {:DOWN, ^tree_down, :process, ^old_tree, _}, 1000
      assert_receive :reconciled_retained_store, 3000
      # Reconciliation's public ready call is an entered/finished barrier, not
      # a sampled sleep. This root can publish the independently ready sibling.
      new_boot = GenServer.whereis({:via, Registry, {registry, :runtime_boot}})
      boot_state = await_boot(new_boot)
      original_options = Enum.find(boot_state.options[:workers], &(&1[:id] == "guarded"))
      assert original_options[:connection_owner] == lane
      assert %{capacity: 2, charged: 1} = Connections.snapshot(lane)
      assert Process.alive?(session) and Process.alive?(resource)
      assert Registry.lookup(registry, {authority, :worker, "guarded"}) == []
      value = Atom.to_string(lost)

      assert %Outcome{status: :completed, value: ^value} =
               Snakepit.Executor.invoke(
                 Snakepit.worker("sibling", authority_id: authority),
                 request("echo", value),
                 runtime: Snakepit.Runtime.ref(registry: registry, authority_id: authority)
               )
    end

    settled = make_ref()

    trace = fn observer, event, _ ->
      if match?(
           {:noreply, %{sessions: sessions, endpoint: nil}} when map_size(sessions) == 0,
           event
         ),
         do: send(observer, settled)

      observer
    end

    :ok = :sys.install(lane.owner, {trace, self()})
    send(session, :open_return)
    assert_receive {:topology_socket_retiring, ^resource, ^session}, 1000
    assert %{charged: 1} = Connections.snapshot(lane)
    send(resource, :finish)
    assert_receive {:DOWN, ^resource_down, :process, ^resource, :normal}, 1000
    assert_receive {:DOWN, ^session_down, :process, ^session, :normal}, 1000
    assert_receive ^settled, 1000
    :sys.remove(lane.owner, trace)
    tree = GenServer.whereis({:via, Registry, {registry, :runtime_children}})
    assert {:ok, replacement} = Supervisor.restart_child(tree, {:worker, "guarded"})
    assert replacement != original
    assert %{charged: 0} = Connections.snapshot(lane)
    refute_received :unexpected_topology_bind
  end

  test "status never substitutes a local startup error for unsupported owner placement" do
    start_supervised!(
      {Snakepit.Runtime,
       authority_id: "host",
       workers: [
         [
           id: "offline",
           admission_mode: :trusted_dynamic,
           admission_policy: fixture_policy(),
           binding: Binding,
           binding_options: [unavailable: true]
         ]
       ]}
    )

    target = Snakepit.worker("offline", authority_id: "host", node: "remote-owner")
    assert %{error: %{code: :unsupported_placement}} = Snakepit.status(target)
  end

  test "two custodians cannot name the same owned intent, even through separate stores" do
    workers =
      for {worker, store} <- [{"a", "one"}, {"b", "two"}] do
        [
          id: worker,
          admission_mode: :trusted_dynamic,
          admission_policy: fixture_policy(),
          binding: Binding,
          binding_options: [],
          lifecycle: [store: store, intent: %{id: "same-workload"}]
        ]
      end

    stores =
      for id <- ["one", "two"],
          do: [id: id, provider: RecoveryStore, provider_options: [observer: self()]]

    assert_raise ArgumentError,
                 "owned intent identities must be unique across the topology",
                 fn ->
                   Snakepit.Config.validate!(workers: workers, lifecycle_stores: stores)
                 end

    refute_receive :reconciled_retained_store, 0
  end

  test "unresolved owned launch fences only that slot" do
    start_supervised!(
      {Snakepit.Runtime,
       authority_id: "host",
       lifecycle_stores: [
         [id: "store", provider: RecoveryStore, provider_options: [observer: self()]]
       ],
       workers: [
         [
           id: "owned",
           admission_mode: :trusted_dynamic,
           admission_policy: fixture_policy(),
           binding: Binding,
           binding_options: [],
           lifecycle: [store: "store", intent: %{id: "host-owned"}]
         ],
         [
           id: "other",
           admission_mode: :trusted_dynamic,
           admission_policy: fixture_policy(),
           binding: Binding,
           binding_options: [observer: self(), worker_id: "other", incarnation: "clean"]
         ]
       ]}
    )

    assert_receive :reconciled_retained_store

    assert %Outcome{status: :rejected} =
             Snakepit.invoke(Snakepit.worker("owned", authority_id: "host"), request("echo"))

    assert %Outcome{status: :completed} =
             Snakepit.invoke(Snakepit.worker("other", authority_id: "host"), request("echo"))
  end

  defp await_boot(pid) do
    tag = make_ref()

    watch = fn parent, event, _ ->
      case event do
        {:noreply, %{result: :ok}} -> send(parent, tag)
        _ -> :ok
      end

      parent
    end

    :ok = :sys.install(pid, {watch, self()})

    try do
      if :sys.get_state(pid).result != :ok, do: assert_receive(^tag, 3000)
      %{result: :ok} = :sys.get_state(pid)
    after
      :sys.remove(pid, watch)
    end
  end
end
