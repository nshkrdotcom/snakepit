defmodule Snakepit.Worker.Guest.HistoryTest do
  use ExUnit.Case, async: true

  alias Snakepit.Core.{
    Definition,
    Frame,
    GuestMessage,
    Invocation,
    Operation,
    OperationRef,
    Outcome,
    Request,
    Target,
    Trace
  }

  alias Snakepit.Worker.Guest.State
  alias Snakepit.Test.GuestFixture, as: Fixture

  # Independent model labels map here to real reducer events:
  # death -> down; native_renew -> custody result; guest_renew -> framed read;
  # publish -> confirm; ack/ack_fail -> correlated custody result/failure.
  defp base(ttl \\ nil) do
    hello = Fixture.hello(ttl)

    State.new(
      %{id: "worker", containment: :group, ttl: ttl, hard_ms: 20_000, reserve_ms: 10},
      %{
        target: %Target{authority_id: "authority", selector: {:worker, "worker"}},
        sid: <<1::128>>,
        hello: hello
      },
      0
    )
    |> Map.merge(%{
      acquire: make_ref(),
      guest_grant: Fixture.grant(ttl),
      selected_limits: GuestMessage.limits()
    })
  end

  defp id(char), do: String.duplicate(char, 32)

  defp step(state, event, now \\ 1),
    do:
      State.step(
        state,
        {:input, event, Enum.map(1..32, fn _ -> make_ref() end),
         %{packet: id("4"), scope: id("5"), write: <<6::128>>}},
        now
      )

  defp request do
    %Request{
      request_id: id("7"),
      attempt_id: id("8"),
      budget_ms: 1000,
      trace: %Trace{trace_id: id("9"), span_id: String.duplicate("a", 16)},
      operation: %Operation{namespace: "example", name: "echo", payload: nil}
    }
  end

  defp caller(stage),
    do: %{
      owner: self(),
      token: make_ref(),
      request: request(),
      deadline: 1000,
      monitor: make_ref(),
      timer: make_ref(),
      dispatched: false,
      stage: stage,
      operation: nil,
      definition: nil
    }

  defp lease do
    %{
      seq: 1,
      until: 10_000,
      hard: 20_000,
      ttl: 3000,
      reserve: 10,
      pending: true,
      due: false,
      sent_at: 0,
      expiry: make_ref(),
      renew_timer: make_ref()
    }
  end

  defmodule ResultDefinition do
    def validate_result(_, value), do: if(is_binary(value), do: :ok, else: :error)
  end

  defp terminal_read(value) do
    ref =
      OperationRef.new(
        "operation",
        "c796d37c6d491e8f0c6e9b83eed34c15c0f377f9f0f3cbb3216fbbf776da6325"
      )

    request = %{request() | operation: %Invocation{ref: ref, input: %{"value" => value}}}
    operation = %Operation{namespace: "example", name: "echo", ref: ref, payload: value}

    definition = %Definition{
      ref: ref,
      binding_id: "binding",
      adapter: ResultDefinition,
      result: :copy,
      spec: %{}
    }

    terminal_read(request, operation, definition, value)
  end

  defp terminal_read(request, operation, definition, value) do
    active = %{
      caller(:invoking)
      | request: request,
        operation: operation,
        definition: definition,
        dispatched: true
    }

    session = Fixture.fence()

    sent = GuestMessage.invocation(request, operation, 1000)
    packet = GuestMessage.request("invoke", id("4"), %{"fence" => session, "request" => sent}, 1)

    outcome =
      Map.take(sent, ~w(request_id attempt_id trace))
      |> Map.merge(%{
        "status" => "completed",
        "worker" => nil,
        "value" => GuestMessage.value(value),
        "error" => nil,
        "result_validity" => "unchecked",
        "resource_safety" => "unassessed"
      })

    bytes =
      Frame.encode(
        Map.merge(packet, %{
          "kind" => "reply",
          "status" => "ok",
          "body" => %{"fence" => session, "outcome" => outcome}
        })
      )

    active = Map.put(active, :packet, packet)
    token = make_ref()

    state = %{
      base()
      | phase: :ready,
        acquired: true,
        lane: true,
        active: active,
        packet: packet,
        session: session,
        reading: MapSet.new([:stdout]),
        pending: %{token => %{command: {:read, :stdout, 0, 131_072}, accepted: true}}
    }

    event =
      {:custody,
       {:result, token, :read,
        %{
          channel: :stdout,
          cursor: 0,
          next_cursor: byte_size(bytes),
          data: bytes,
          eof?: false,
          gap: nil
        }}}

    {state, event, active}
  end

  test "a waiting caller sees carrier preparation failure before any custody acquisition" do
    {starting, _} = step(%{base() | acquire: nil}, :start)
    {waiting, _} = step(starting, {:ready, :caller})
    token = waiting.carrier_preparation

    {closed, effects} =
      step(waiting, {:carrier_prepared, token, {:error, :carrier_preparation_failed}})

    assert closed.phase == :closed

    assert [{:reply, :caller, {:error, %{code: :carrier_preparation_failed}}}] =
             Enum.filter(effects, &match?({:reply, :caller, _}, &1))

    refute Enum.any?(effects, &match?({:begin, _, _}, &1))
  end

  test "read ACK before scope confirmation never starts another frame" do
    alias Snakepit.Core.Scope
    fence = Fixture.fence()

    scope =
      Scope.to_map(%Scope{
        authority_id: fence["authority_id"],
        authority_epoch: fence["authority_epoch"],
        domain_id: "worker",
        domain_epoch: fence["domain_epoch"],
        id: id("5"),
        owner_id: "owner"
      })

    op = %Operation{namespace: "snakepit.resource", name: "open_scope", payload: scope}
    {s, result, caller} = terminal_read(%{request() | operation: op}, op, nil, scope)
    {s, effects} = step(s, result)
    assert Enum.any?(effects, &match?({:publication, _, _, _, _, _}, &1))
    [{ack, %{command: {:ack, :stdout, cursor}}}] = Map.to_list(s.pending)
    {s, _} = step(s, {:custody, {:result, ack, :ack, %{channel: :stdout, cursor: cursor}}}, 2)
    assert s.pending == %{}
    assert s.active.stage == :publication
    {s, effects} = step(s, {:confirm, caller.token, self(), self(), true}, 3)
    assert s.active == nil
    assert {:call_return, caller.token} in effects
  end

  test "terminal assessment precedes later deadline, owner death and custody loss" do
    for value <- ["copied", nil] do
      {state, receipt, active} = terminal_read(value)
      {known, effects} = step(state, receipt, 999)
      evidence = known.recent_attempt

      assert %{delivery_status: :completed, execution_status: :completed, knowledge_revision: 0} =
               evidence

      refute Map.has_key?(evidence, :value)
      [{:deliver, _, outcome}] = Enum.filter(effects, &match?({:deliver, _, _}, &1))
      assert %Outcome{status: :completed} = outcome

      assert [{:deliver, active.token, outcome}] ==
               Enum.filter(effects, &match?({:deliver, _, _}, &1))

      assert known.active == nil
      assert :release_lane not in effects

      if is_binary(value) do
        assert outcome.value == value and outcome.result_validity == :valid
        assert known.phase == :ready
      else
        assert outcome.error.code == :invalid_foreign_result
        assert outcome.result_validity == :invalid and outcome.resource_safety == :quarantine
        assert known.phase == :closing
        assert Enum.any?(effects, &match?({:custody, _, :kill, _, _}, &1))
      end

      failure = Snakepit.Custody.failure(:binding_lost, :possible, [], %{id: state.sid})

      final =
        Enum.reduce(
          [
            {:timer, active.timer},
            {:down, active.monitor, active.owner},
            {:custody, {:lost, failure}}
          ],
          known,
          fn event, current ->
            {next, effects} = step(current, event, 1001)
            assert next.recent_attempt == evidence
            refute Enum.any?(effects, &match?({:deliver, _, _}, &1))
            next
          end
        )

      assert final.phase == :closed
    end
  end

  test "a terminal first observed at the deadline retains evidence without publishing success" do
    {state, receipt, active} = terminal_read("copied")
    {next, effects} = step(state, receipt, active.deadline)

    assert %{
             delivery_status: :unknown,
             execution_status: :completed,
             result_validity: :valid,
             knowledge_revision: 1
           } = next.recent_attempt

    refute Map.has_key?(next.recent_attempt, :value)

    assert [{:deliver, token, %Outcome{status: :unknown}}] =
             Enum.filter(effects, &match?({:deliver, _, _}, &1))

    assert token == active.token
    assert next.phase == :closing
    refute Enum.any?(effects, &match?({:publication, _, _, _, _, _}, &1))
  end

  test "busy carrier followed by unsent caller deadline cancels every retry" do
    token = make_ref()
    caller = caller(:preparing)

    s = %{
      base()
      | phase: :ready,
        active: caller,
        lane: true,
        carrier: %{token: token, bytes: "frame", deadline: 1000, kind: :packet, wake: nil},
        pending: %{token => %{command: :carrier, accepted: false}}
    }

    {s, _} = step(s, {:carrier, token, :busy})
    wake = s.carrier.wake
    {s, effects} = step(s, {:timer, caller.timer}, 1000)
    assert s.carrier == nil and s.active == nil
    assert {:cancel_timer, wake} in effects
    {_, late} = step(s, {:timer, wake}, 1001)
    refute Enum.any?(late, &match?({:carrier_send, _, _, _}, &1))
  end

  test "parked caller death releases only maintenance that already settled" do
    for pending <- [true, false] do
      caller = caller(:preparing)

      s = %{
        base(3000)
        | phase: :ready,
          refreshing: caller,
          lane: true,
          lease: %{lease() | pending: pending}
      }

      {next, effects} = step(s, {:down, caller.monitor, caller.owner})
      assert next.refreshing == nil
      assert :release_lane in effects == not pending
    end
  end

  test "failed graceful close encoding requests original kill rather than only final wait" do
    token = make_ref()

    s = %{
      base()
      | phase: :closing,
        acquired: true,
        cleanup_timer: {make_ref(), 8000},
        packet: GuestMessage.request("close", id("4"), %{}, 1),
        pending: %{token => %{command: :encode, accepted: false}}
    }

    {next, effects} = step(s, {:encoded, token, {:error, :invalid_frame}})
    assert next.packet == nil
    assert Enum.any?(effects, &match?({:custody, _, :kill, _, _}, &1))
    refute Enum.any?(effects, &match?({:custody, _, {:wait, :final}, _, _}, &1))
  end

  test "validated local close releases the carrier before awaiting native exit" do
    session = Fixture.fence()

    packet = GuestMessage.request("close", id("4"), %{"fence" => session}, 1)

    reply =
      Map.merge(packet, %{
        "kind" => "reply",
        "status" => "ok",
        "body" => %{"fence" => session, "cleanup" => %{"state" => "complete"}}
      })

    s = %{
      base()
      | phase: :closing,
        acquired: true,
        local_phase: :ready,
        session: session,
        cleanup_timer: {make_ref(), 8000},
        packet: packet
    }

    {next, effects} = step(s, {:local, Frame.encode(reply)})
    assert [:local_close, {:custody, _, {:wait, :final}, 8000, nil}] = effects
    assert next.packet == nil and next.local_phase == :closed
  end

  test "ordinary observations cannot move the original native lease start" do
    {s, _} = Fixture.start(base(3000), &step/3)

    facts = Fixture.facts(s.sid, %{lease: %{started_at: 0}})

    {s, _} = step(s, {:custody, {:acquired, s.acquire, facts}}, 1)
    status = make_ref()
    s = %{s | pending: Map.put(s.pending, status, %{command: :status, accepted: true})}

    {s, _} =
      step(
        s,
        {:custody, {:result, status, :status, %{facts | lease: %{remaining_ms: 500}}}},
        2500
      )

    packet = GuestMessage.request("hello", id("4"), s.hello, 0)

    body = Fixture.ready(s.hello)

    reply = Map.merge(packet, %{"kind" => "reply", "status" => "ok", "body" => body})
    bytes = Frame.encode(reply)
    token = make_ref()

    s = %{
      s
      | packet: packet,
        hello_origin: 0,
        reading: MapSet.new([:stdout]),
        pending:
          Map.put(s.pending, token, %{command: {:read, :stdout, 0, 131_072}, accepted: true})
    }

    {s, _} =
      step(
        s,
        {:custody,
         {:result, token, :read,
          %{
            channel: :stdout,
            cursor: 0,
            next_cursor: byte_size(bytes),
            data: bytes,
            eof?: false,
            gap: nil
          }}},
        2500
      )

    assert s.lease.until == 3000
    assert s.lease_start == 0
  end

  test "confirmed publication holds Pool grant until guest renewal and read ACK settle" do
    native = make_ref()
    caller = caller(:publication)
    ticket = make_ref()

    session = Fixture.fence()

    s = %{
      base(3000)
      | phase: :ready,
        session: session,
        active: caller,
        lane: true,
        lease: lease(),
        reservation: %{
          pool: self(),
          ticket: ticket,
          grant: nil,
          caller_monitor: nil,
          watch: nil,
          timer: nil
        },
        pending: %{native => %{command: {:renew, 1}, accepted: true}}
    }

    {s, _} = step(s, {:custody, {:result, native, :renew, %{sequence: 1, remaining_ms: 3000}}})
    assert s.lease.due
    {s, effects} = step(s, {:confirm, caller.token, caller.owner, {self(), make_ref()}, true}, 2)
    refute :release_lane in effects
    refute {:call_return, caller.token} in effects
    assert s.packet["method"] == "renew"

    reply =
      Map.merge(s.packet, %{
        "kind" => "reply",
        "status" => "ok",
        "body" =>
          Map.merge(s.packet["body"], %{
            "lease_ms" => 3000,
            "grant_remaining_ms" => 3000,
            "hard_remaining_ms" => 19_998
          })
      })

    bytes = Frame.encode(reply)
    read = make_ref()

    s = %{
      s
      | reading: MapSet.new([:stdout]),
        pending:
          Map.put(s.pending, read, %{command: {:read, :stdout, 0, 131_072}, accepted: true})
    }

    {s, effects} =
      step(
        s,
        {:custody,
         {:result, read, :read,
          %{
            channel: :stdout,
            cursor: 0,
            next_cursor: byte_size(bytes),
            data: bytes,
            eof?: false,
            gap: nil
          }}},
        3
      )

    assert s.lease.seq == 2
    refute :release_lane in effects
    refute {:call_return, caller.token} in effects
    {ack, _} = Enum.find(s.pending, fn {_, p} -> match?({:ack, :stdout, _}, p.command) end)

    {s, effects} =
      step(s, {:custody, {:result, ack, :ack, %{channel: :stdout, cursor: byte_size(bytes)}}}, 4)

    assert s.reservation == nil

    assert Enum.filter(effects, fn effect ->
             effect == :release_lane or
               match?({:send, _, {:disposition, _, _, _}}, effect) or
               match?({:call_return, _}, effect)
           end) == [
             :release_lane,
             {:send, self(), {:disposition, ticket, :self, :resolved}},
             {:call_return, caller.token}
           ]
  end

  test "retirement closes admission before the stop caller receives confirmation" do
    token = make_ref()
    from = {self(), make_ref()}
    final = %{cleanup: {:confirmed, :group}}

    s = %{
      base()
      | phase: :closing,
        stop: from,
        final: final,
        pending: %{token => %{command: {:retire, final}, accepted: true}}
    }

    {_, effects} = step(s, {:custody, {:retired, token, %{final: final}}})

    assert [:shutdown, {:reply, ^from, {:ok, ^final}}] =
             Enum.filter(effects, &(&1 == :shutdown or match?({:reply, ^from, _}, &1)))
  end

  test "custody loss cannot masquerade as confirmed Pool retirement" do
    ticket = make_ref()

    s = %{
      base()
      | phase: :ready,
        lane: true,
        reservation: %{
          pool: self(),
          ticket: ticket,
          grant: nil,
          caller_monitor: nil,
          watch: nil,
          timer: nil
        }
    }

    failure = Snakepit.Custody.failure(:guardian_lost, :possible, [], %{id: s.sid})
    {next, effects} = step(s, {:custody, {:lost, failure}})
    assert next.phase == :closed
    refute Enum.any?(effects, &match?({:send, _, {:disposition, _, _, :retired}}, &1))
    assert :shutdown in effects
  end

  test "uncertain native final evidence is retained without successful retirement" do
    token = make_ref()

    final = %{
      cleanup: :unconfirmed,
      containment_actual: :group,
      termination_reason: :guardian_lost
    }

    s = %{
      base()
      | phase: :closing,
        acquired: true,
        pending: %{token => %{command: {:wait, :final}, accepted: true}}
    }

    {next, effects} = step(s, {:custody, {:result, token, :final, final}})
    assert next.final == final and next.phase == :closed
    refute Enum.any?(effects, &match?({:custody, _, {:retire, _}, _, _}, &1))
  end

  test "ordinary observation cannot substitute a different original custody fence" do
    original = Fixture.facts(<<1::128>>)
    identity = original.identity
    s = %{base() | phase: :ready, acquired: true, facts: original}

    for facts <- [
          nil,
          %{original | identity: %{identity | generation: 9}}
        ] do
      {next, effects} = step(s, {:custody, {:observation, 1, 1, facts}})
      assert next.phase == :closing
      assert Enum.any?(effects, &match?({:custody, _, :kill, _, _}, &1))
    end
  end

  # Independent two-caller/two-member permission model. The concrete reducer
  # histories above and Pool histories exercise the corresponding effects.
  test "bounded lane histories preserve custody, publication and single dispatch" do
    initial = %{
      jobs:
        for(
          _ <- 0..1,
          do: %{
            live: true,
            stage: :queued,
            member: nil,
            sent: false,
            receipt: nil,
            replied: false,
            published: false,
            scope: nil
          }
        )
        |> List.to_tuple(),
      members:
        for(
          id <- [101, 202],
          do: %{
            id: id,
            lane: :idle,
            job: nil,
            ack: false,
            renewing: false,
            excluded: false,
            cleanup: :unresolved
          }
        )
        |> List.to_tuple(),
      debt: MapSet.new(),
      dispatch: []
    }

    events = ~w(reserve claim withdraw death deadline send_accepted send_unsent
      terminal_copy terminal_handle publish ack ack_fail native_renew guest_renew
      retire_proof retire_unresolved)a

    actions =
      for(j <- 0..1, m <- 0..1, event <- events, do: {event, j, m}) ++
        for(m <- 0..1, do: {:exclude, 0, m})

    {seen, _, covered} =
      Enum.reduce(1..7, {MapSet.new([initial]), [initial], MapSet.new()}, fn _,
                                                                             {seen, frontier,
                                                                              covered} ->
        {next, covered} =
          for s <- frontier,
              {event, _, _} = action <- actions,
              candidate = lane_step(s, action),
              candidate != s,
              reduce: {MapSet.new(), covered} do
            {next, covered} ->
              lane_transition(s, candidate, action)

              next =
                if MapSet.member?(seen, candidate), do: next, else: MapSet.put(next, candidate)

              {next, MapSet.put(covered, event)}
          end

        {MapSet.union(seen, next), next, covered}
      end)

    assert MapSet.size(seen) > 1000
    assert MapSet.subset?(MapSet.new([:exclude | events]), covered)

    # Replay the important longer histories, including death at every cut.
    claim = [{:reserve, 0, 0}, {:claim, 0, 0}]
    accepted = claim ++ [{:send_accepted, 0, 0}]
    handle = accepted ++ [{:terminal_handle, 0, 0}]
    publish = handle ++ [{:publish, 0, 0}]

    for cut <- 0..length(publish) do
      {before, after_death} = Enum.split(publish, cut)
      lane_replay(initial, before ++ [{:death, 0, 0}] ++ after_death)
    end

    s =
      lane_replay(
        initial,
        accepted ++
          [
            {:terminal_copy, 0, 0},
            {:ack_fail, 0, 0},
            {:deadline, 0, 0},
            {:retire_proof, 0, 0},
            {:terminal_copy, 0, 0},
            {:publish, 0, 0}
          ]
      )

    assert %{receipt: :copy, replied: true} = elem(s.jobs, 0)
    assert elem(s.members, 0).cleanup == :confirmed
    assert MapSet.size(s.debt) == 0

    s = lane_replay(initial, claim ++ [{:native_renew, 0, 0}, {:death, 0, 0}])
    assert elem(s.members, 0).renewing
    s = lane_replay(s, [{:guest_renew, 0, 0}, {:send_accepted, 0, 0}])
    assert s.dispatch == [] and elem(s.members, 0).lane == :idle

    s =
      lane_replay(
        initial,
        handle ++ [{:death, 0, 0}, {:publish, 0, 0}, {:retire_unresolved, 0, 0}]
      )

    assert %{receipt: :handle, published: false} = elem(s.jobs, 0)
    assert s.debt == MapSet.new([{0, 0}])

    scoped = lane_job(initial, 0, %{scope: 0})

    s =
      lane_replay(scoped, [
        {:exclude, 0, 0},
        {:reserve, 1, 1},
        {:claim, 1, 1},
        {:send_accepted, 1, 1},
        {:terminal_copy, 1, 1},
        {:ack, 1, 1}
      ])

    assert %{stage: :rejected, replied: true} = elem(s.jobs, 0)
    assert %{stage: :completed, replied: true} = elem(s.jobs, 1)
    assert elem(s.members, 1).lane == :idle
    refute Enum.any?(Tuple.to_list(s.jobs), &(&1.stage == :queued))
  end

  defp lane_job(s, j, changes),
    do: %{s | jobs: put_elem(s.jobs, j, Map.merge(elem(s.jobs, j), changes))}

  defp lane_member(s, m, changes),
    do: %{s | members: put_elem(s.members, m, Map.merge(elem(s.members, m), changes))}

  defp lane_release(s, m) do
    w = elem(s.members, m)
    if w.ack or w.renewing, do: s, else: lane_member(s, m, %{lane: :idle, job: nil})
  end

  defp lane_retire(s, j, m),
    do: %{
      lane_member(s, m, %{lane: :retiring, excluded: true})
      | debt: MapSet.put(s.debt, {j, m})
    }

  defp lane_step(s, {:exclude, _, m}) do
    Enum.reduce(0..1, lane_member(s, m, %{excluded: true}), fn j, s ->
      job = elem(s.jobs, j)

      if job.scope == m and job.stage == :queued,
        do: lane_job(s, j, %{stage: :rejected, replied: true}),
        else: s
    end)
  end

  defp lane_step(s, {:reserve, j, m}) do
    job = elem(s.jobs, j)
    w = elem(s.members, m)

    if job.live and job.stage == :queued and w.lane == :idle and not w.excluded and
         job.scope in [nil, m],
       do:
         s
         |> lane_job(j, %{stage: :reserved, member: m})
         |> lane_member(m, %{lane: :reserved, job: j}),
       else: s
  end

  defp lane_step(s, {event, j, _}) when event in [:death, :deadline, :withdraw] do
    job = elem(s.jobs, j)
    m = job.member

    cond do
      job.stage == :queued ->
        lane_job(s, j, %{live: event != :death, stage: :rejected, replied: event != :death})

      is_nil(m) or job.stage in [:rejected, :retired] ->
        s

      true ->
        withdraw_job(s, job, event, j, m)
    end
  end

  defp lane_step(s, {event, j, m}) do
    job = elem(s.jobs, j)
    w = elem(s.members, m)

    if job.member != m or w.job != j do
      s
    else
      lane_event(event, s, j, m, job, w)
    end
  end

  defp lane_event(:claim, s, j, m, job, w) when w.lane == :reserved and job.live do
    s |> lane_job(j, %{stage: :claimed}) |> lane_member(m, %{lane: :claimed})
  end

  defp lane_event(:native_renew, s, _, m, _, w)
       when w.lane in [:claimed, :executing, :publishing] and not w.renewing do
    lane_member(s, m, %{
      renewing: true,
      lane: if(w.lane == :claimed, do: :refreshing, else: w.lane)
    })
  end

  defp lane_event(:guest_renew, s, _, m, job, w) when w.renewing and w.lane != :retiring do
    next =
      lane_member(s, m, %{
        renewing: false,
        lane: if(job.stage == :claimed, do: :claimed, else: w.lane)
      })

    if job.stage in [:canceled, :completed], do: lane_release(next, m), else: next
  end

  defp lane_event(:send_accepted, s, j, m, job, w)
       when w.lane == :claimed and job.live and not w.renewing and not job.sent do
    next =
      s
      |> lane_job(j, %{sent: true, stage: :executing})
      |> lane_member(m, %{lane: :executing})

    %{next | dispatch: [{j, m} | s.dispatch]}
  end

  defp lane_event(:send_unsent, s, j, m, job, w) when w.lane == :claimed and not job.sent do
    s |> lane_job(j, %{stage: :rejected, replied: true}) |> lane_release(m)
  end

  defp lane_event(:terminal_copy, s, j, m, job, w)
       when w.lane == :executing and is_nil(job.receipt) do
    s
    |> lane_job(j, %{receipt: :copy, stage: :completed, replied: true})
    |> lane_member(m, %{ack: true})
  end

  defp lane_event(:terminal_handle, s, j, m, job, w)
       when w.lane == :executing and is_nil(job.receipt) do
    s
    |> lane_job(j, %{receipt: :handle, stage: :publishing})
    |> lane_member(m, %{lane: :publishing, ack: true})
  end

  defp lane_event(:publish, s, j, m, job, w)
       when w.lane == :publishing and job.live and job.receipt == :handle do
    s
    |> lane_job(j, %{stage: :completed, replied: true, published: true})
    |> lane_release(m)
  end

  defp lane_event(:ack, s, _, m, job, w) when w.ack do
    next = lane_member(s, m, %{ack: false})
    if job.stage == :completed, do: lane_release(next, m), else: next
  end

  defp lane_event(:ack_fail, s, j, m, _, w) when w.ack do
    lane_retire(s, j, m)
  end

  defp lane_event(event, s, j, m, _, w)
       when event in [:retire_proof, :retire_unresolved] and w.lane == :retiring do
    proof = event == :retire_proof

    next =
      s
      |> lane_job(j, %{stage: :retired})
      |> lane_member(m, %{
        lane: :idle,
        job: nil,
        ack: false,
        renewing: false,
        cleanup: if(proof, do: :confirmed, else: :unresolved)
      })

    if proof, do: %{next | debt: MapSet.delete(s.debt, {j, m})}, else: next
  end

  defp lane_event(_, s, _, _, _, _), do: s

  defp withdraw_job(s, job, event, j, m) do
    w = elem(s.members, m)

    if w.job != j or (event == :withdraw and w.lane != :reserved) do
      s
    else
      next =
        lane_job(s, j, %{
          live: job.live and event != :death,
          stage: :canceled,
          replied: job.replied or event != :death
        })

      if job.sent or w.lane == :publishing,
        do: lane_retire(next, j, m),
        else: lane_release(next, m)
    end
  end

  defp lane_replay(initial, events) do
    Enum.reduce(events, initial, fn event, state ->
      next = lane_step(state, event)
      lane_transition(state, next, event)
      next
    end)
  end

  defp lane_transition(previous, s, {event, _, _}) do
    for j <- 0..1 do
      before = elem(previous.jobs, j)
      after_job = elem(s.jobs, j)
      if before.receipt, do: assert(after_job.receipt == before.receipt)
      if before.replied, do: assert(after_job.replied)
      if before.published, do: assert(after_job.published)

      if after_job.published and not before.published do
        assert event == :publish and before.live and before.stage == :publishing
        assert before.receipt == :handle
      end

      assert_dispatch(previous, event, j, before, after_job)
    end

    lane_invariant(s)
  end

  defp assert_dispatch(previous, event, j, before, after_job) do
    if after_job.sent and not before.sent do
      assert event == :send_accepted and before.live and before.stage == :claimed
      assert %{lane: :claimed, job: ^j, renewing: false} = elem(previous.members, before.member)
    end
  end

  defp lane_invariant(s) do
    assert Enum.map(Tuple.to_list(s.members), & &1.id) == [101, 202]
    dispatched = Enum.map(s.dispatch, &elem(&1, 0))
    assert length(dispatched) == length(Enum.uniq(dispatched))
    occupied = for w <- Tuple.to_list(s.members), not is_nil(w.job), do: w.job
    assert length(occupied) == length(Enum.uniq(occupied))
    for {j, m} <- s.dispatch, do: assert(elem(s.jobs, j).member == m)
    for {_, m} <- s.debt, do: assert(%{excluded: true, cleanup: :unresolved} = elem(s.members, m))

    for job <- Tuple.to_list(s.jobs) do
      refute job.sent and job.stage == :queued
      if job.published, do: assert(job.receipt == :handle and job.replied)
    end
  end
end
