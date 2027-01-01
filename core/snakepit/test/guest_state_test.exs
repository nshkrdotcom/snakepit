defmodule Snakepit.Worker.Guest.StateTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{GuestMessage, Invocation, OperationRef, Request, Target, Trace}
  alias Snakepit.Worker.Guest.State
  alias Snakepit.Test.GuestFixture, as: Fixture

  defp base do
    State.new(
      %{id: "worker", containment: :group, ttl: nil, catalog: nil},
      %{
        target: %Target{authority_id: "authority", selector: {:worker, "worker"}},
        sid: <<1::128>>,
        hello: Fixture.hello()
      },
      0
    )
    |> Map.merge(%{
      acquire: make_ref(),
      guest_grant: Fixture.grant(),
      selected_limits: GuestMessage.limits()
    })
  end

  defp step(state, event, time \\ 1) do
    State.step(
      state,
      {:input, event, Enum.map(1..32, fn _ -> make_ref() end),
       %{packet: String.duplicate("a", 32), scope: String.duplicate("b", 32), write: <<3::128>>}},
      time
    )
  end

  defp request do
    %Request{
      request_id: String.duplicate("1", 32),
      attempt_id: String.duplicate("2", 32),
      trace: %Trace{trace_id: String.duplicate("3", 32), span_id: String.duplicate("4", 16)},
      budget_ms: 1000,
      operation: %Invocation{
        ref:
          OperationRef.new(
            "operation",
            "c796d37c6d491e8f0c6e9b83eed34c15c0f377f9f0f3cbb3216fbbf776da6325"
          ),
        input: %{"value" => nil}
      }
    }
  end

  defp reading(channel, packet \\ nil) do
    token = make_ref()

    state = %{
      base()
      | phase: :ready,
        packet: packet,
        acquired: true,
        pending: %{token => %{command: {:read, channel, 0, 100}, accepted: true}},
        reading: MapSet.new([channel])
    }

    {state, token}
  end

  test "an impossible budget is refused before renewal, even during maintenance" do
    short = %{Fixture.grant(1000) | until: 999}
    token = make_ref()

    for {lease, guest} <- [{nil, short}, {%{short | pending: true}, Fixture.grant()}] do
      state = %{base() | phase: :ready, lease: lease, guest_grant: guest}
      {next, effects} = step(state, {:offer, self(), token, request(), 1001, true})

      assert {:deliver, ^token, %{status: :rejected, error: %{code: :insufficient_lease}}} =
               List.keyfind(effects, :deliver, 0)

      assert next.refreshing == nil and next.active == nil
      assert next.lease == lease and next.guest_grant == guest
    end
  end

  test "captured stdout invalidates a local session" do
    sub = make_ref()

    s = %{
      base()
      | phase: :ready,
        acquired: true,
        local_phase: :ready,
        monitor: sub,
        notice: :ready
    }

    facts = Fixture.facts(s.sid, %{stdout: %{next: 1}, stderr: %{next: 0}})

    {next, effects} = step(s, {:custody, {:observation, sub, 1, facts}})
    assert next.phase == :closing
    assert Enum.any?(effects, &match?({:custody, _, :kill, _, _}, &1))
  end

  test "zero-advance EOF terminates a stderr read without another read" do
    {state, token} = reading(:stderr)
    state = %{state | lane: true}

    {next, effects} =
      step(
        state,
        {:custody,
         {:result, token, :read,
          %{channel: :stderr, cursor: 0, next_cursor: 0, data: "", eof?: true, gap: nil}}}
      )

    assert MapSet.member?(next.eof, :stderr)
    assert :release_lane in effects
    refute Enum.any?(effects, &match?({:custody, _, {:read, _, _, _}, _, _}, &1))
  end

  test "native truncation preserves the reason and ends protocol authority only for stdout" do
    for channel <- [:stdout, :stderr], reason <- [:drain_timeout, :read_failure] do
      {state, token} = reading(channel)

      read = %{
        channel: channel,
        cursor: 0,
        next_cursor: 0,
        data: "",
        eof?: true,
        gap: nil,
        truncation: reason
      }

      {next, effects} = step(state, {:custody, {:result, token, :read, read}})
      assert {:diagnostic, :stream_truncated, %{channel: channel, reason: reason}} in effects

      if channel == :stdout do
        assert next.phase == :closing
        assert Enum.any?(effects, &match?({:custody, _, :kill, _, _}, &1))
      else
        assert next.phase == :ready and MapSet.member?(next.eof, :stderr)
      end
    end
  end

  test "stderr gap is consumed and acknowledged, stdout gap retires custody" do
    for channel <- [:stderr, :stdout] do
      {state, token} = reading(channel)

      {next, effects} =
        step(
          state,
          {:custody,
           {:result, token, :read,
            %{
              channel: channel,
              cursor: 0,
              next_cursor: 4,
              data: "",
              eof?: false,
              gap: {0, 4, :truncated}
            }}}
        )

      if channel == :stderr do
        assert next.stderr == 4
        assert Enum.any?(effects, &match?({:custody, _, {:ack, :stderr, 4}, _, _}, &1))
      else
        assert next.phase == :closing
        assert Enum.any?(effects, &match?({:custody, _, :kill, _, _}, &1))
      end
    end
  end

  test "invalid cursor and zero-progress non-EOF cannot spin" do
    for {cursor, next_cursor, data} <- [{1, 2, "x"}, {0, 0, ""}, {0, 3, "x"}] do
      {state, token} = reading(:stderr)

      {next, _} =
        step(
          state,
          {:custody,
           {:result, token, :read,
            %{
              channel: :stderr,
              cursor: cursor,
              next_cursor: next_cursor,
              data: data,
              eof?: false,
              gap: nil
            }}}
        )

      assert next.phase == :closing
    end
  end

  test "stop before acquisition accepts the original late custody and only cleans it" do
    {starting, _} = Fixture.start(base(), &step/3)
    acquire = starting.acquire
    {closing, _} = step(starting, {:stop, {self(), make_ref()}})

    facts = Fixture.facts(starting.sid)

    {next, effects} = step(closing, {:custody, {:acquired, acquire, facts}})
    assert next.sid == starting.sid and next.acquired
    assert next.phase == :closing
    refute Enum.any?(effects, &match?({:custody, _, :kill, _, _}, &1))
    refute Enum.any?(effects, &match?({:begin, _, _}, &1))
  end

  test "dead parked caller cannot cancel renewal or be resurrected" do
    monitor = make_ref()

    caller = %{
      owner: self(),
      token: make_ref(),
      monitor: monitor,
      timer: make_ref(),
      request: request(),
      deadline: 100
    }

    lease = %{
      seq: 1,
      pending: true,
      due: false,
      until: 200,
      hard: 1000,
      ttl: 300,
      reserve: 10,
      sent_at: 0,
      renew_timer: make_ref(),
      expiry: make_ref()
    }

    packet =
      GuestMessage.request(
        "renew",
        String.duplicate("a", 32),
        %{"fence" => Fixture.fence(), "renewal_seq" => "1"},
        1
      )

    state = %{
      base()
      | phase: :ready,
        lease: lease,
        packet: packet,
        refreshing: caller,
        lane: true
    }

    {dead, effects} = step(state, {:down, monitor, self()})
    assert dead.refreshing == nil and dead.packet == packet and dead.lease == lease
    refute Enum.any?(effects, &match?({:custody, _, :kill, _, _}, &1))
    {stale, effects} = step(dead, {:refreshed, caller.token, true})
    assert stale.active == nil
    refute Enum.any?(effects, &match?({:prepare, _, _, _, _}, &1))
  end

  test "unaccepted writes are canceled before a rejected caller releases its lane" do
    token = make_ref()
    timer = make_ref()

    active = %{
      owner: self(),
      token: make_ref(),
      request: request(),
      monitor: make_ref(),
      timer: timer,
      dispatched: false,
      stage: :preparing,
      deadline: 10
    }

    state = %{
      base()
      | phase: :ready,
        active: active,
        lane: true,
        pending: %{token => %{command: {:write, <<1::128>>, 0, "x"}, accepted: false}}
    }

    {next, effects} = step(state, {:timer, timer}, 10)
    refute State.pending?(next, token)
    assert Enum.count(effects, &match?({:deliver, _, _}, &1)) == 1
    {_, stale_effects} = step(next, {:custody, {:accepted, token}}, 11)
    refute Enum.any?(stale_effects, &match?({:deliver, _, _}, &1))
  end

  test "deadline cancels an unaccepted carrier wake and settles once" do
    token = make_ref()
    timer = make_ref()
    wake = make_ref()

    active = %{
      owner: self(),
      token: make_ref(),
      request: request(),
      monitor: make_ref(),
      timer: timer,
      dispatched: false,
      stage: :preparing,
      deadline: 10
    }

    state = %{
      base()
      | phase: :ready,
        active: active,
        lane: true,
        carrier: %{token: token, bytes: "frame", kind: :packet, deadline: 10, wake: wake},
        pending: %{token => %{command: :carrier, accepted: false}}
    }

    {next, effects} = step(state, {:timer, timer}, 10)
    assert next.carrier == nil
    refute State.pending?(next, token)
    assert {:cancel_timer, wake} in effects
    assert :release_lane in effects
    assert Enum.count(effects, &match?({:deliver, _, _}, &1)) == 1
    {_, stale_effects} = step(next, {:timer, wake}, 11)
    refute Enum.any?(stale_effects, &match?({:carrier_send, _, _, _}, &1))

    # The same deadline after dispatch must not advertise a reusable member.
    ticket = make_ref()

    dispatched = %{
      state
      | active: %{active | dispatched: true},
        carrier: nil,
        pending: %{},
        reservation: %{
          pool: self(),
          ticket: ticket,
          grant: nil,
          caller_monitor: nil,
          watch: nil,
          timer: nil
        }
    }

    {retiring, effects} = step(dispatched, {:timer, timer}, 10)
    assert retiring.phase == :closing and retiring.reservation.ticket == ticket
    assert {:call_return, active.token} in effects
    assert Enum.any?(effects, &match?({:deliver, _, %{status: :unknown}}, &1))
    refute :release_lane in effects
    refute Enum.any?(effects, &match?({:send, _, {:disposition, _, _, :resolved}}, &1))
  end

  test "busy local packet retries exact bytes under its original deadline" do
    token = make_ref()

    state = %{
      base()
      | phase: :ready,
        carrier: %{token: token, bytes: "frame", kind: :packet, deadline: 30, wake: nil},
        pending: %{token => %{command: :carrier, accepted: false}}
    }

    {busy, _} = step(state, {:carrier, token, :busy}, 1)
    {retry, effects} = step(busy, {:timer, busy.carrier.wake}, 11)
    assert {:carrier_send, token, "frame", 30} in effects
    {accepted, _} = step(retry, {:carrier, token, :accepted}, 12)
    assert accepted.carrier == nil
    refute State.pending?(accepted, token)
  end
end
