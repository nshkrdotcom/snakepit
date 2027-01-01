defmodule Snakepit.RetirementTest do
  use ExUnit.Case, async: true

  alias Snakepit.Core.{
    Catalog,
    Definition,
    Invocation,
    Operation,
    OperationRef,
    Outcome,
    Request,
    Trace
  }

  alias Snakepit.Inbox
  alias Snakepit.Worker.{Guest, Publication}

  defmodule DefinitionAdapter do
    def lower(definition, %{"value" => input}, _),
      do:
        {:ok,
         %Snakepit.Core.Operation{
           namespace: "example",
           name: "echo",
           ref: definition.ref,
           payload: input
         }}

    def validate_result(_, value), do: if(is_binary(value), do: :ok, else: :error)
  end

  defmodule FakeCustody do
    @behaviour Snakepit.Custody
    alias Snakepit.Core.Frame

    def begin(profile, sid, _deadline, token) do
      facts = Snakepit.Test.GuestFixture.facts(sid)

      state = %{
        observer: profile.observer,
        facts: facts,
        subscription: make_ref(),
        revision: 0,
        input: "",
        output: "",
        method: nil,
        ack_barrier: profile.ack_barrier,
        eof: Map.get(profile, :eof, false),
        loss_after_terminal: Map.get(profile, :loss_after_terminal, false)
      }

      send(profile.observer, {:begun, self(), sid})
      {state, [{:accepted, token}, {:acquired, token, facts}]}
    end

    def command(state, token, command, _, _) do
      next = %{state | revision: state.revision + 1}
      {next, events} = run(next, token, command)
      {next, [{:accepted, token} | events]}
    end

    defp run(state, token, :monitor),
      do:
        {state,
         [
           {:result, token, :monitor,
            %{subscription: state.subscription, observation: state.facts}},
           {:observation, state.subscription, 1, state.facts}
         ]}

    defp run(state, token, {:ack_monitor, _, _}),
      do: {state, [{:result, token, :ack_monitor, :ok}]}

    defp run(state, token, {:write, id, offset, bytes}) do
      {:ok, packets, rest} = Frame.feed(state.input, bytes, linked: true)

      next =
        Enum.reduce(packets, %{state | input: rest}, fn packet, acc ->
          body = reply(packet)
          response = Map.merge(packet, %{"kind" => "reply", "status" => "ok", "body" => body})
          %{acc | output: Frame.encode(response), method: packet["method"]}
        end)

      {next,
       [
         {:result, token, :write,
          %{
            op_id: id,
            input_offset: offset,
            accepted_bytes: byte_size(bytes),
            written_bytes: byte_size(bytes),
            state: :written
          }}
       ]}
    end

    defp run(state, token, {:read, :stdout, cursor, maximum}) do
      count = min(maximum, byte_size(state.output))
      <<data::binary-size(^count), rest::binary>> = state.output

      receipt =
        {:result, token, :read,
         %{
           channel: :stdout,
           cursor: cursor,
           next_cursor: cursor + byte_size(data),
           data: data,
           eof?: state.eof and state.method == "invoke" and rest == "",
           gap: nil
         }}

      events =
        if state.loss_after_terminal and state.method == "invoke" and rest == "" do
          failure =
            Snakepit.Custody.failure(:binding_lost, :possible, [token], state.facts.identity)

          [receipt, {:lost, failure}]
        else
          [receipt]
        end

      {%{state | output: rest}, events}
    end

    defp run(
           %{method: "invoke", ack_barrier: true, output: ""} = state,
           token,
           {:ack, :stdout, cursor}
         ) do
      send(state.observer, {:ack_barrier, self(), token, cursor, state.revision})
      {state, []}
    end

    defp run(state, token, {:ack, channel, cursor}),
      do: {state, [{:result, token, :ack, %{channel: channel, cursor: cursor}}]}

    defp run(state, token, :close_stdin), do: {state, [{:result, token, :close_stdin, :ok}]}

    defp run(state, token, :kill) do
      send(state.observer, {:native_stop_entered, self()})
      {state, [{:result, token, :stop, :requested}]}
    end

    defp run(state, token, {:wait, :final}) do
      final = %{
        id: state.facts.identity.owner_token,
        incarnation: <<2::128>>,
        cleanup: {:confirmed, :group},
        containment_actual: :group
      }

      {state, [{:result, token, :final, final}]}
    end

    defp run(state, token, {:retire, final}),
      do: {state, [{:retired, token, %{final: final, cleanup: final.cleanup}}]}

    defp reply(%{"method" => "hello", "body" => body}), do: Snakepit.Test.GuestFixture.ready(body)

    defp reply(%{"method" => "close", "body" => body}),
      do: %{"fence" => body["fence"], "cleanup" => %{"state" => "complete"}}

    defp reply(%{"method" => "invoke", "body" => body}) do
      request = body["request"]

      outcome =
        Map.take(request, ~w(request_id attempt_id trace))
        |> Map.merge(%{
          "status" => "completed",
          "worker" => nil,
          "value" => request["operation"]["payload"],
          "error" => nil,
          "result_validity" => "unchecked",
          "resource_safety" => "unassessed"
        })

      body |> Map.delete("request") |> Map.put("outcome", outcome)
    end

    def message(state, {:complete_ack, token, cursor}) do
      {state, [{:result, token, :ack, %{channel: :stdout, cursor: cursor}}]}
    end

    def message(state, {:fail_ack, token}) do
      next = %{state | revision: state.revision + 1}

      {next,
       [
         {:failed, token,
          Snakepit.Custody.failure(:ack_failed, :possible, [token], state.facts.identity)}
       ]}
    end

    def message(_, _), do: :unmatched

    def terminate(state) do
      send(state.observer, {:terminated, state.revision, state.facts.identity.owner_token})
      :ok
    end
  end

  test "actual shell preserves terminal evidence and returns reusable capacity only after ACK" do
    ref =
      OperationRef.new(
        "operation",
        "c796d37c6d491e8f0c6e9b83eed34c15c0f377f9f0f3cbb3216fbbf776da6325"
      )

    definition = %Definition{
      ref: ref,
      binding_id: "binding",
      adapter: DefinitionAdapter,
      result: :copy,
      spec: %{}
    }

    {:ok, catalog} = Catalog.new("catalog", "deployment", [definition])

    profile = %{
      id: "worker",
      catalog: catalog,
      digest: String.duplicate("a", 64),
      release: String.duplicate("b", 64),
      containment: :group,
      ttl: nil,
      observer: self(),
      ack_barrier: true
    }

    {:ok, endpoint} = Guest.start_link(Snakepit.Test.GuestFixture.profile(profile), FakeCustody)
    assert :ok = Guest.await_ready(endpoint, 1000)
    assert_receive {:begun, ^endpoint, original}
    {:ok, target, options} = Guest.context(endpoint)
    {^endpoint, inbox, ^target} = options[:gate]
    token = :erlang.alias()

    request = %Request{
      request_id: String.duplicate("3", 32),
      attempt_id: String.duplicate("4", 32),
      budget_ms: 1000,
      trace: %Trace{trace_id: String.duplicate("5", 32), span_id: String.duplicate("6", 16)},
      operation: %Invocation{ref: ref, input: %{"value" => "copied"}}
    }

    assert Inbox.post(
             inbox,
             {:direct, token, request, System.monotonic_time(:millisecond) + 1000}
           )

    assert_receive {^token,
                    %Outcome{status: :completed, value: "copied", result_validity: :valid}},
                   1000

    assert_receive {:ack_barrier, ^endpoint, ack_token, cursor, _}
    assert :busy = Inbox.try_post(inbox, {:direct, token, request, 0})
    refute_receive {:call_return, ^token}, 0
    send(endpoint, {:complete_ack, ack_token, cursor})
    assert_receive {:call_return, ^token}, 1000
    refute_receive {^token, _}, 0
    :erlang.unalias(token)

    caller =
      Task.async(fn ->
        first =
          Guest.invoke(
            target,
            %{
              request
              | request_id: String.duplicate("7", 32),
                attempt_id: String.duplicate("7", 32)
            },
            options
          )

        second =
          Guest.invoke(
            target,
            %{
              request
              | request_id: String.duplicate("8", 32),
                attempt_id: String.duplicate("8", 32)
            },
            options
          )

        {first, second}
      end)

    assert_receive {:ack_barrier, ^endpoint, ack_token, cursor, _}, 1000
    send(endpoint, {:complete_ack, ack_token, cursor})
    assert_receive {:ack_barrier, ^endpoint, ack_token, _, revision}, 1000
    monitor = Process.monitor(endpoint)
    send(endpoint, {:fail_ack, ack_token})

    assert {%Outcome{status: :completed, value: "copied"},
            %Outcome{status: :completed, value: "copied"}} = Task.await(caller, 1000)

    assert_receive {:terminated, final_revision, ^original}, 1000
    assert final_revision > revision
    assert_receive {:DOWN, ^monitor, :process, ^endpoint, :normal}, 1000
  end

  test "terminal data with EOF preserves copied receipt and retires the closed guest" do
    ref =
      OperationRef.new(
        "operation",
        "c796d37c6d491e8f0c6e9b83eed34c15c0f377f9f0f3cbb3216fbbf776da6325"
      )

    definition = %Definition{
      ref: ref,
      binding_id: "binding",
      adapter: DefinitionAdapter,
      result: :copy,
      spec: %{}
    }

    {:ok, catalog} = Catalog.new("catalog", "deployment", [definition])

    profile = %{
      id: "worker",
      catalog: catalog,
      digest: String.duplicate("a", 64),
      release: String.duplicate("b", 64),
      containment: :group,
      ttl: nil,
      observer: self(),
      ack_barrier: false,
      eof: true
    }

    {:ok, endpoint} = Guest.start_link(Snakepit.Test.GuestFixture.profile(profile), FakeCustody)
    assert :ok = Guest.await_ready(endpoint, 1000)
    {:ok, target, options} = Guest.context(endpoint)

    request = %Request{
      request_id: String.duplicate("3", 32),
      attempt_id: String.duplicate("4", 32),
      budget_ms: 1000,
      trace: %Trace{trace_id: String.duplicate("5", 32), span_id: String.duplicate("6", 16)},
      operation: %Invocation{ref: ref, input: %{"value" => "copied"}}
    }

    monitor = Process.monitor(endpoint)
    assert %Outcome{status: :completed, value: "copied"} = Guest.invoke(target, request, options)
    assert_receive {:DOWN, ^monitor, :process, ^endpoint, :normal}, 1000
  end

  test "one adapter batch preserves assessed terminals while loss prevents resource publication" do
    ref =
      OperationRef.new(
        "operation",
        "c796d37c6d491e8f0c6e9b83eed34c15c0f377f9f0f3cbb3216fbbf776da6325"
      )

    definition = %Definition{
      ref: ref,
      binding_id: "binding",
      adapter: DefinitionAdapter,
      result: :copy,
      spec: %{}
    }

    {:ok, catalog} = Catalog.new("catalog", "deployment", [definition])

    for kind <- [:copy, :invalid, :scope] do
      profile = %{
        id: "worker",
        catalog: catalog,
        digest: String.duplicate("a", 64),
        release: String.duplicate("b", 64),
        containment: :group,
        ttl: nil,
        observer: self(),
        ack_barrier: false,
        loss_after_terminal: true
      }

      {:ok, endpoint} = Guest.start_link(Snakepit.Test.GuestFixture.profile(profile), FakeCustody)
      assert :ok = Guest.await_ready(endpoint, 1000)
      assert_receive {:begun, ^endpoint, original}
      {:ok, target, options} = Guest.context(endpoint)
      {^endpoint, inbox, ^target} = options[:gate]
      monitor = Process.monitor(endpoint)
      token = :erlang.alias()

      operation =
        case kind do
          :copy ->
            %Invocation{ref: ref, input: %{"value" => "copied"}}

          :invalid ->
            %Invocation{ref: ref, input: %{"value" => nil}}

          :scope ->
            %Operation{namespace: "snakepit.resource", name: "open_scope", payload: "owner"}
        end

      request = %Request{
        request_id: String.duplicate("3", 32),
        attempt_id: String.duplicate("4", 32),
        budget_ms: 1000,
        trace: %Trace{trace_id: String.duplicate("5", 32), span_id: String.duplicate("6", 16)},
        operation: operation
      }

      assert Inbox.post(
               inbox,
               {:direct, token, request, System.monotonic_time(:millisecond) + 1000}
             )

      assert_receive {^token, delivery}, 1000
      assert_receive {:terminated, revision, ^original}, 1000
      assert revision > 0
      assert_receive {:DOWN, ^monitor, :process, ^endpoint, :normal}, 1000

      case kind do
        :copy ->
          assert %Outcome{status: :completed, value: "copied", result_validity: :valid} = delivery
          assert_receive {:call_return, ^token}, 1000

        :invalid ->
          assert %Outcome{
                   status: :completed,
                   value: nil,
                   error: %{code: :invalid_foreign_result},
                   result_validity: :invalid,
                   resource_safety: :quarantine
                 } = delivery

          assert_receive {:call_return, ^token}, 1000

        :scope ->
          assert %Publication{result: %Outcome{status: :completed, value: scope}} = delivery
          assert scope["owner_id"] == "owner"

          assert %Outcome{status: :unknown, error: %{code: :resource_delivery_unknown}} =
                   Publication.accept(delivery)
      end

      refute_receive {^token, _}, 0
      refute_receive {:call_return, ^token}, 0
      :erlang.unalias(token)
    end
  end

  defmodule AcquisitionBarrier do
    @behaviour Snakepit.Custody
    def begin(profile, sid, _, token) do
      state = %{
        phase: profile.cut,
        observer: profile.observer,
        sid: sid,
        acquire: token,
        stop: nil,
        kills: 0
      }

      send(state.observer, {:acquisition_barrier, self(), state.phase, sid})
      {state, [{:accepted, token}]}
    end

    def command(state, token, :kill, _, _) do
      send(state.observer, {:stop_barrier, self(), token})
      {%{state | stop: token, kills: state.kills + 1}, [{:accepted, token}]}
    end

    def command(state, token, {:wait, :final}, _, _) do
      final = %{
        id: state.sid,
        incarnation: <<2::128>>,
        containment_actual: :group,
        cleanup: {:confirmed, :group}
      }

      {state, [{:accepted, token}, {:result, token, :final, final}]}
    end

    def command(state, token, {:retire, final}, _, _),
      do:
        {state, [{:accepted, token}, {:retired, token, %{final: final, cleanup: final.cleanup}}]}

    def message(%{phase: :plan} = state, :resume_acquisition) do
      failure = Snakepit.Custody.failure(:startup_cancelled, :not_applied, [], nil)
      {state, [{:failed, state.acquire, failure}]}
    end

    def message(state, :resume_acquisition) do
      identity = %{id: state.sid, incarnation: <<2::128>>}

      acquisition =
        if state.phase == :start do
          {:acquired, state.acquire, Snakepit.Test.GuestFixture.facts(state.sid)}
        else
          {:failed, state.acquire,
           Snakepit.Custody.failure(:startup_cancelled, :possible, [], identity)}
        end

      {state, [acquisition, {:result, state.stop, :stop, :requested}]}
    end

    def message(_, _), do: :unmatched

    def terminate(state) do
      send(state.observer, {:acquisition_retired, state.sid, state.kills})
      :ok
    end
  end

  test "resource admission preserves requirements and holds its worker through actual DOWN" do
    observer = self()
    {:ok, catalog} = Catalog.new("resource-catalog", "resource-deployment", [])

    profile =
      Snakepit.Test.GuestFixture.profile(%{
        id: "worker",
        catalog: catalog,
        release: String.duplicate("a", 64),
        digest: String.duplicate("b", 64),
        ttl: nil,
        containment: :group,
        observer: observer,
        ack_barrier: false
      })

    policy = profile.admission_policy

    profile = %{
      profile
      | admission_policy: fn request, authority, access ->
          send(observer, {:policy_entered, self(), request})

          receive do
            :release_policy -> policy.(request, authority, access)
          end
        end
    }

    {:ok, endpoint} = Guest.start_link(profile, FakeCustody)
    assert :ok = Guest.await_ready(endpoint, 1000)
    {:ok, target, options} = Guest.context(endpoint)
    requirements = %Snakepit.Core.Requirements{isolation: :external}

    opening =
      Task.async(fn ->
        Guest.open_scope(
          target,
          "owner",
          Keyword.merge(options, budget_ms: 100, requirements: requirements)
        )
      end)

    assert_receive {:policy_entered, policy_pid, proposed}, 1000
    assert proposed.requirements == requirements
    assert proposed.operation.namespace == "snakepit.resource"
    assert proposed.operation.payload["owner_id"] == "owner"
    policy_monitor = Process.monitor(policy_pid)
    assert {:ok, ^target, _} = Guest.context(endpoint)
    assert {:error, _} = Task.await(opening, 1000)
    state = :sys.get_state(endpoint)
    assert state.preparation.pid == policy_pid
    assert state.state.scopes == %{} and state.state.lane
    stopping = Task.async(fn -> Guest.stop(endpoint) end)
    assert_receive {:native_stop_entered, ^endpoint}, 1000
    state = :sys.get_state(endpoint)
    assert state.state.closure_result != nil
    assert Process.alive?(endpoint) and Process.alive?(policy_pid)
    assert Task.yield(stopping, 0) == nil
    send(policy_pid, :release_policy)
    assert_receive {:DOWN, ^policy_monitor, :process, ^policy_pid, :normal}, 1000
    assert {:ok, %{cleanup: {:confirmed, :group}}} = Task.await(stopping, 1000)
    refute_received {:policy_entered, _, _}
  end

  test "real shell stop at every acquisition cut retains one original cleanup lane" do
    for cut <- [:plan, :prepare, :connect, :start] do
      profile = %{
        id: "worker",
        release: String.duplicate("a", 64),
        digest: String.duplicate("b", 64),
        ttl: nil,
        containment: :group,
        cut: cut,
        observer: self()
      }

      {:ok, endpoint} =
        Guest.start_link(Snakepit.Test.GuestFixture.profile(profile), AcquisitionBarrier)

      assert_receive {:acquisition_barrier, ^endpoint, ^cut, original}
      ready = Task.async(fn -> Guest.await_ready(endpoint, 1000) end)
      stopping = Task.async(fn -> Guest.stop(endpoint) end)
      assert_receive {:stop_barrier, ^endpoint, _}
      send(endpoint, :resume_acquisition)
      assert {:ok, proof} = Task.await(stopping, 1000)
      assert proof.cleanup == if(cut == :plan, do: :not_started, else: {:confirmed, :group})
      assert {:error, _} = Task.await(ready, 1000)
      assert_receive {:acquisition_retired, ^original, 1}
      refute_receive {:stop_barrier, ^endpoint, _}, 0
    end
  end
end
