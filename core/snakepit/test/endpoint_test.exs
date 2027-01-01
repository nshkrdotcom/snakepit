defmodule Snakepit.Worker.EndpointTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Error, Handle, Operation, Outcome, Request, Scope, Trace, Value}
  alias Snakepit.Worker.{Endpoint, Publication}

  defp fixture_policy do
    fn request, authority, access ->
      alias Snakepit.Core.{Admission, Principal}

      approved =
        (access.dispatch.namespace == "example" and access.dispatch.name in ~w(echo nested)) or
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
    def connect(opts) do
      {:ok, opts,
       %{
         worker_id: opts[:id],
         incarnation_id: opts[:incarnation],
         capabilities: %{
           "serial" => true,
           "resources" => true,
           "capability_schema" => "snakepit.capabilities/1",
           "operations" => %{"example" => true, "snakepit.resource" => true}
         }
       }}
    end

    def execute(connection, request) do
      send(connection[:test], {:dispatched, self(), request})

      receive do
        {:complete, value} -> Outcome.completed(request, value)
        {:fail, phase} -> {:error, phase, Error.new(:connection_lost)}
      end
    end

    def disconnect(connection) do
      send(connection[:test], {:disconnected, connection[:id]})
      :ok
    end
  end

  defp request(id, budget \\ 5_000) do
    %Request{
      request_id: id,
      attempt_id: id <> "-attempt",
      budget_ms: budget,
      operation: %Operation{namespace: "example", name: "echo", payload: nil},
      trace: %Trace{trace_id: "one-trace", span_id: id <> "-span"}
    }
  end

  defp endpoint(id) do
    start_supervised!(
      {Endpoint,
       authority_id: "test-host",
       id: id,
       admission_mode: :trusted_dynamic,
       admission_policy: fixture_policy(),
       binding: Binding,
       binding_options: [id: id, incarnation: id <> "-inc", test: self()]},
      id: id
    )
  end

  defp refute_dispatch(endpoint) do
    assert %{active: nil, publication: nil} = :sys.get_state(endpoint)
    refute_received {:dispatched, _, _}
  end

  test "a suspended endpoint accepts a single wake and discards expired work" do
    pid = endpoint("paused")
    :ok = :sys.suspend(pid)

    try do
      assert %Outcome{status: :unknown, error: %{code: :deadline_exceeded}} =
               Endpoint.invoke(pid, request("held", 5))

      assert {:error, %Error{code: :busy}} = Endpoint.open_scope(pid, "owner")

      assert %Outcome{status: :rejected, error: %{code: :busy}} =
               Endpoint.invoke(pid, request("second"))

      assert {:messages, [{:inbox, 0, _}]} = Process.info(pid, :messages)
    after
      :sys.resume(pid)
    end

    assert Endpoint.status(pid).eligibility == :ready
    refute_received {:dispatched, _, _}
    task = Task.async(fn -> Endpoint.invoke(pid, request("fresh")) end)
    assert_receive {:dispatched, worker, %{request_id: "fresh"}}, 1000
    send(worker, {:complete, 1})
    assert %Outcome{value: 1} = Task.await(task)
  end

  test "direct public invocation executes without starting a pool" do
    endpoint = endpoint("direct")
    request = request("call")
    task = Task.async(fn -> Endpoint.invoke(endpoint, request) end)
    assert_receive {:dispatched, binding_task, received}
    assert received.request_id == request.request_id
    assert received.budget_ms <= request.budget_ms
    assert received.trace == request.trace
    send(binding_task, {:complete, 42})
    assert %Outcome{status: :completed, value: 42, trace: trace} = Task.await(task)
    assert trace == request.trace
    assert Endpoint.status(endpoint).eligibility == :ready
  end

  test "busy direct endpoint rejects while another explicit endpoint keeps executing" do
    first = endpoint("first")
    second = endpoint("second")
    task = Task.async(fn -> Endpoint.invoke(first, request("first-call")) end)
    assert_receive {:dispatched, first_task, _}

    assert %Outcome{status: :rejected, error: %Error{code: :busy}} =
             Endpoint.invoke(first, request("busy"))

    other = Task.async(fn -> Endpoint.invoke(second, request("second-call")) end)
    assert_receive {:dispatched, second_task, _}
    send(second_task, {:complete, "second"})
    assert %Outcome{status: :completed, value: "second"} = Task.await(other)
    send(first_task, {:complete, "first"})
    assert %Outcome{status: :completed, value: "first"} = Task.await(task)
  end

  test "postdispatch attached connection loss is unknown and quarantines without replay" do
    endpoint = endpoint("attached")
    task = Task.async(fn -> Endpoint.invoke(endpoint, request("uncertain")) end)
    assert_receive {:dispatched, binding_task, _}
    monitor = Process.monitor(binding_task)
    send(binding_task, {:fail, :possibly_dispatched})
    assert %Outcome{status: :unknown} = Task.await(task)
    assert_receive {:DOWN, ^monitor, :process, ^binding_task, _}, 5_000
    assert Endpoint.status(endpoint).eligibility == :quarantined
    assert %Outcome{status: :rejected} = Endpoint.invoke(endpoint, request("later"))
    refute_dispatch(endpoint)
  end

  test "proven predispatch connection failure rejects and allows a later call" do
    endpoint = endpoint("not-sent")
    task = Task.async(fn -> Endpoint.invoke(endpoint, request("not-sent-call")) end)
    assert_receive {:dispatched, binding_task, _}
    send(binding_task, {:fail, :not_dispatched})
    assert %Outcome{status: :rejected} = Task.await(task)
    assert Endpoint.status(endpoint).eligibility == :ready
  end

  test "original caller death remains visible through a forwarding task" do
    endpoint = endpoint("owner")

    test_process = self()

    owner =
      spawn(fn ->
        receive do
          {:publish, delivery} -> send(test_process, {:published, Publication.accept(delivery)})
        end

        receive do
          :stop -> :ok
        end
      end)

    task = Task.async(fn -> Endpoint.invoke(endpoint, request("owned-call"), caller: owner) end)
    assert_receive {:dispatched, _, _}
    Process.exit(owner, :kill)
    assert %Outcome{status: :unknown, error: %Error{code: :caller_down}} = Task.await(task)
    assert Endpoint.status(endpoint).eligibility == :quarantined
  end

  test "postdispatch deadline settles once and late task replies cannot reopen endpoint" do
    endpoint = endpoint("deadline")
    task = Task.async(fn -> Endpoint.invoke(endpoint, request("timed", 100)) end)
    assert_receive {:dispatched, binding_task, _}
    assert %Outcome{status: :unknown, error: %Error{code: :deadline_exceeded}} = Task.await(task)
    send(binding_task, {:complete, "late"})
    assert Endpoint.status(endpoint).eligibility == :quarantined
  end

  test "authoritative custody loss settles active work once and ignores late success" do
    endpoint = endpoint("custody-loss")
    controller = self()
    :sys.replace_state(endpoint, &%{&1 | ownership: {:owned, controller}})
    task = Task.async(fn -> Endpoint.invoke(endpoint, request("custody-call")) end)
    assert_receive {:dispatched, binding_task, _}
    state = :sys.get_state(endpoint)
    ref = state.active.task.ref
    monitor = Process.monitor(binding_task)
    send(endpoint, {:snakepit_custody_lost, controller})
    assert %Outcome{status: :unknown, error: %{code: :custody_lost}} = Task.await(task)
    assert Process.alive?(binding_task)
    assert %{pending_effects: %{retiring_invocation: 1}} = Endpoint.status(endpoint)
    refute_received {:DOWN, ^monitor, :process, ^binding_task, _}
    send(endpoint, {ref, Outcome.completed(request("custody-call"), "late")})
    assert %{pending_effects: %{retiring_invocation: 1}} = Endpoint.status(endpoint)
    send(binding_task, {:complete, "actual late result"})
    assert_receive {:DOWN, ^monitor, :process, ^binding_task, :normal}
    final = :sys.get_state(endpoint)
    assert final.active == nil and final.publication == nil
    assert final.eligibility == :quarantined
    assert final.scopes == %{} and final.cleanup == []
  end

  test "scope owner survives a forwarding task and provenance is not a second authority" do
    endpoint = endpoint("scoped")
    owner = self()
    opening = Task.async(fn -> Endpoint.open_scope(endpoint, "owner-token", caller: owner) end)
    assert_receive {:dispatched, opening_task, opening_request}
    assert opening_request.operation.namespace == "snakepit.resource"
    assert opening_request.operation.name == "open_scope"
    send(opening_task, {:complete, nil})
    assert {:ok, %Scope{} = scope} = Publication.accept(Task.await(opening))
    assert Endpoint.status(endpoint).scope_count == 1
    annotated = %{scope | pool: %{"selected_by" => "pool-a"}}
    invocation = %{request("resource-call") | scope: annotated}
    task = Task.async(fn -> Endpoint.invoke(endpoint, invocation, caller: owner) end)
    assert_receive {:dispatched, binding_task, _}
    send(binding_task, {:complete, "alive"})
    assert %Outcome{status: :completed, value: "alive"} = Task.await(task)
    assert Endpoint.status(endpoint).scope_count == 1
  end

  test "nested stale handle rejects before guest execution" do
    endpoint = endpoint("handles")
    owner = self()
    opening = Task.async(fn -> Endpoint.open_scope(endpoint, "handle-owner", caller: owner) end)
    assert_receive {:dispatched, opening_task, _}
    monitor = Process.monitor(opening_task)
    send(opening_task, {:complete, nil})
    assert {:ok, scope} = Publication.accept(Task.await(opening))
    assert_receive {:DOWN, ^monitor, :process, ^opening_task, _}, 5_000

    handle = %Handle{
      authority_id: scope.authority_id,
      authority_epoch: scope.authority_epoch,
      domain_id: scope.domain_id,
      domain_epoch: "replaced-incarnation",
      scope_id: scope.id,
      scope_generation: scope.generation,
      owner_id: scope.owner_id,
      id: "object",
      kind: "object"
    }

    operation = %Operation{
      namespace: "example",
      name: "nested",
      payload: %Value.Extension{
        namespace: "python",
        name: "tuple",
        value: [%{"inside" => handle}]
      }
    }

    invocation = %{request("stale") | scope: scope, operation: operation}

    assert %Outcome{status: :rejected, error: %Error{code: :stale_handle}} =
             Endpoint.invoke(endpoint, invocation)

    refute_dispatch(endpoint)
  end

  test "owner loss revokes scopes and runs bounded cleanup without a pool" do
    endpoint = endpoint("scope-owner")

    test_process = self()

    owner =
      spawn(fn ->
        receive do
          {:publish, delivery} -> send(test_process, {:published, Publication.accept(delivery)})
        end

        receive do
          :stop -> :ok
        end
      end)

    trace = %Trace{trace_id: "scope-creation-trace", span_id: "scope-span"}

    opening =
      Task.async(fn ->
        Endpoint.open_scope(endpoint, "cleanup-owner", caller: owner, trace: trace)
      end)

    assert_receive {:dispatched, opening_task, _}
    send(opening_task, {:complete, nil})
    send(owner, {:publish, Task.await(opening)})
    assert_receive {:published, {:ok, scope}}
    Process.exit(owner, :kill)
    assert_receive {:dispatched, cleanup_task, cleanup_request}
    assert cleanup_request.operation.name == "close_scope"
    assert cleanup_request.scope.id == scope.id
    assert cleanup_request.trace == trace
    assert cleanup_request.operation.payload["reason"] == "owner_down"
    assert Endpoint.status(endpoint).scope_count == 0
    send(cleanup_task, {:complete, nil})
  end

  test "reconnect to the same uncertain incarnation never revives execution" do
    endpoint = endpoint("reconnect")
    task = Task.async(fn -> Endpoint.invoke(endpoint, request("lost")) end)
    assert_receive {:dispatched, binding_task, _}
    monitor = Process.monitor(binding_task)
    send(binding_task, {:fail, :possibly_dispatched})
    assert %Outcome{status: :unknown} = Task.await(task)
    assert_receive {:DOWN, ^monitor, :process, ^binding_task, _}, 5_000
    assert {:error, %Error{code: :quiescence_unproven}} = Endpoint.reconnect(endpoint)
    assert Endpoint.status(endpoint).eligibility == :quarantined
    refute_dispatch(endpoint)
  end

  test "invalid budget is a predispatch rejection and does not crash authority" do
    endpoint = endpoint("invalid-request")

    assert %Outcome{status: :rejected} =
             Endpoint.invoke(endpoint, %{request("invalid") | budget_ms: nil})

    assert Endpoint.status(endpoint).eligibility == :ready
  end

  test "raw invocation cannot bypass resource ownership bookkeeping" do
    endpoint = endpoint("resource-protocol")

    request = %{
      request("forged-open")
      | operation: %Operation{
          namespace: "snakepit.resource",
          name: "open_scope",
          payload: %{}
        }
    }

    assert %Outcome{status: :rejected, error: %Error{code: :reserved_operation}} =
             Endpoint.invoke(endpoint, request)

    assert Endpoint.status(endpoint).scope_count == 0
    refute_dispatch(endpoint)
  end

  test "resource and timer limits must be positive integers" do
    Process.flag(:trap_exit, true)

    assert {:error, _} =
             Endpoint.start_link(
               authority_id: "test",
               id: "invalid-limits",
               admission_mode: :trusted_dynamic,
               admission_policy: fixture_policy(),
               binding: Binding,
               binding_options: [id: "invalid-limits", incarnation: "inc", test: self()],
               max_scopes: 0
             )
  end

  test "malformed resource success never publishes an unconfirmed scope" do
    endpoint = endpoint("invalid-resource-reply")
    owner = self()
    opening = Task.async(fn -> Endpoint.open_scope(endpoint, "owner-token", caller: owner) end)
    assert_receive {:dispatched, task, _}
    send(task, {:complete, "not-the-resource-ack"})
    assert {:error, %Error{code: :scope_open_unknown}} = Task.await(opening)
    assert Endpoint.status(endpoint).scope_count == 0
    assert Endpoint.status(endpoint).eligibility == :quarantined
  end

  test "scope authority loss after submission retains uncertainty and causal identifiers" do
    endpoint = endpoint("lost-scope-authority")
    owner = self()
    trace = %Trace{trace_id: "scope-origin", span_id: "scope-span"}

    opening =
      Task.async(fn ->
        Endpoint.open_scope(endpoint, "owner",
          caller: owner,
          request_id: "open-request",
          attempt_id: "open-attempt",
          trace: trace
        )
      end)

    assert_receive {:dispatched, _,
                    %{request_id: "open-request", attempt_id: "open-attempt", trace: ^trace}}

    Process.exit(endpoint, :kill)
    assert {:error, %Error{code: :scope_open_unknown, details: details}} = Task.await(opening)

    assert details == %{
             "request_id" => "open-request",
             "attempt_id" => "open-attempt",
             "trace_id" => "scope-origin"
           }
  end
end
