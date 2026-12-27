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
    alias Snakepit.Core.{Frame, GuestMessage}

    def begin(profile, sid, _deadline, token) do
      facts = %{
        identity: %{id: sid, incarnation: <<2::128>>},
        freshness: :authoritative,
        containment_actual: :group,
        stdout: %{next: 0, ack: 0},
        stderr: %{next: 0, ack: 0},
        final: nil,
        os_pid: 1,
        lease: nil
      }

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

    defp run(state, token, {:read, :stdout, cursor, _}) do
      data = state.output

      receipt =
        {:result, token, :read,
         %{
           channel: :stdout,
           cursor: cursor,
           next_cursor: cursor + byte_size(data),
           data: data,
           eof?: state.eof and state.method == "invoke",
           gap: nil
         }}

      events =
        if state.loss_after_terminal and state.method == "invoke" do
          failure =
            Snakepit.Custody.failure(:binding_lost, :possible, [token], state.facts.identity)

          [receipt, {:lost, failure}]
        else
          [receipt]
        end

      {%{state | output: ""}, events}
    end

    defp run(%{method: "invoke", ack_barrier: true} = state, token, {:ack, :stdout, cursor}) do
      send(state.observer, {:ack_barrier, self(), token, cursor, state.revision})
      {state, []}
    end

    defp run(state, token, {:ack, channel, cursor}),
      do: {state, [{:result, token, :ack, %{channel: channel, cursor: cursor}}]}

    defp run(state, token, :kill), do: {state, [{:result, token, :stop, :requested}]}

    defp run(state, token, {:wait, :final}) do
      final = %{
        id: state.facts.identity.id,
        incarnation: <<2::128>>,
        cleanup: {:confirmed, :group},
        containment_actual: :group
      }

      {state, [{:result, token, :final, final}]}
    end

    defp run(state, token, {:retire, final}),
      do: {state, [{:retired, token, %{final: final, cleanup: final.cleanup}}]}

    defp reply(%{"method" => "hello", "body" => body}) do
      Map.take(
        body,
        ~w(worker_id authority_epoch domain_epoch release_id deployment_sha256 session_lifetime)
      )
      |> Map.merge(%{
        "session_id" => String.duplicate("1", 32),
        "incarnation_id" => String.duplicate("2", 32),
        "lease_ms" => nil,
        "max_frame_bytes" => 8_388_608,
        "capabilities" =>
          GuestMessage.value(%{"copied" => true, "scoped_buffer" => true, "serial" => true})
      })
    end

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
      send(state.observer, {:terminated, state.revision, state.facts.identity.id})
      :ok
    end
  end

  test "actual shell preserves terminal evidence and returns reusable capacity only after ACK" do
    ref = OperationRef.new("operation", "interface")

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

    {:ok, endpoint} = Guest.start_link(profile, FakeCustody)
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
    ref = OperationRef.new("operation", "interface")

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

    {:ok, endpoint} = Guest.start_link(profile, FakeCustody)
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
    ref = OperationRef.new("operation", "interface")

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

      {:ok, endpoint} = Guest.start_link(profile, FakeCustody)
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
          {:acquired, state.acquire,
           %{
             identity: identity,
             freshness: :authoritative,
             containment_actual: :group,
             lease: nil
           }}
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

      {:ok, endpoint} = Guest.start_link(profile, AcquisitionBarrier)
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
