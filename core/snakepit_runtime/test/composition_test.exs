defmodule Snakepit.CompositionTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Error, Operation, Outcome, Request, Trace}

  defp fixture_policy do
    fn request, authority, access ->
      alias Snakepit.Core.{Admission, Principal}
      approved = (access.dispatch.namespace == "fixture" and access.dispatch.name in ~w(echo hold lost)) or
        (access.dispatch.namespace == "snakepit.resource" and access.dispatch.name in ~w(open_scope close_scope release_handles))
      if access.principal == Principal.local() and approved do
        {:ok, %Admission.Evidence{authority: authority, deployment_id: "approved-fixture", bindings: %{}, isolation: :external},
          %Admission.Grant{authority: authority, deployment_id: "approved-fixture", request: request, access: access}}
      else {:error, Snakepit.Core.Error.new(:admission_denied)} end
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

    root = start_supervised!({Snakepit.Runtime, authority_id: "host", workers: workers, pools: pools})
    for id <- ["a", "b"] do
      [{pid, _}] = Registry.lookup(Snakepit.Registry, {"host", :worker, id})
      assert :ok = Snakepit.Worker.Endpoint.await_ready(pid)
    end
    root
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

    for id <- ["offline", "broken", "healthy"] do
      [{pid, _}] = Registry.lookup(Snakepit.Registry, {"host", :worker, id})
      result = Snakepit.Worker.Endpoint.await_ready(pid)
      if id == "healthy", do: assert(result == :ok), else: assert(match?({:error, _}, result))
    end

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
end
