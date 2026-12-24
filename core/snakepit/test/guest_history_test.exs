defmodule Snakepit.Worker.Guest.HistoryTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Frame, GuestMessage, Operation, Request, Target, Trace}
  alias Snakepit.Worker.Guest.State

  # Independent model labels map here to real reducer events:
  # death -> down; native_renew -> custody result; guest_renew -> framed read;
  # publish -> confirm; ack/ack_fail -> correlated custody result/failure.
  defp base(ttl \\ nil) do
    hello = %{
      "client_id" => id("1"),
      "worker_id" => "worker",
      "release_id" => String.duplicate("a", 64),
      "deployment_sha256" => String.duplicate("b", 64),
      "authority_epoch" => id("2"),
      "domain_epoch" => id("3"),
      "session_ttl_ms" => ttl,
      "max_frame_bytes" => 8_388_608,
      "required_capabilities" => ~w(copied scoped_buffer serial),
      "session_lifetime" => if(ttl, do: "lease", else: "linked")
    }

    State.new(
      %{id: "worker", containment: :group, ttl: ttl, hard_ms: 20000, reserve_ms: 10},
      %{
        target: %Target{authority_id: "authority", selector: {:worker, "worker"}},
        sid: <<1::128>>,
        hello: hello
      },
      0
    )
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
      until: 10000,
      hard: 20000,
      ttl: 3000,
      reserve: 10,
      pending: true,
      due: false,
      sent_at: 0,
      expiry: make_ref(),
      renew_timer: make_ref()
    }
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
        packet: GuestMessage.request("close", id("4"), %{}),
        pending: %{token => %{command: :encode, accepted: false}}
    }

    {next, effects} = step(s, {:encoded, token, {:error, :invalid_frame}})
    assert next.packet == nil
    assert Enum.any?(effects, &match?({:custody, _, :kill, _, _}, &1))
    refute Enum.any?(effects, &match?({:custody, _, {:wait, :final}, _, _}, &1))
  end

  test "validated local close releases the carrier before awaiting native exit" do
    session = %{
      "worker_id" => "worker",
      "authority_epoch" => id("2"),
      "domain_epoch" => id("3"),
      "session_id" => id("5"),
      "incarnation_id" => id("6")
    }

    packet = GuestMessage.request("close", id("4"), session)

    reply =
      Map.merge(packet, %{
        "kind" => "reply",
        "status" => "ok",
        "body" => Map.put(session, "closing", true)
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
    {s, _} = step(base(3000), :start, 0)

    facts = %{
      identity: %{id: s.sid},
      freshness: :authoritative,
      containment_actual: :group,
      lease: %{started_at: 0}
    }

    {s, _} = step(s, {:custody, {:acquired, s.acquire, facts}}, 1)
    status = make_ref()
    s = %{s | pending: Map.put(s.pending, status, %{command: :status, accepted: true})}

    {s, _} =
      step(
        s,
        {:custody, {:result, status, :status, %{facts | lease: %{remaining_ms: 500}}}},
        2500
      )

    packet = GuestMessage.request("hello", id("4"), s.hello)

    body =
      Map.take(
        s.hello,
        ~w(worker_id authority_epoch domain_epoch release_id deployment_sha256 session_lifetime)
      )
      |> Map.merge(%{
        "session_id" => id("5"),
        "incarnation_id" => id("6"),
        "lease_ms" => 3000,
        "max_frame_bytes" => 8_388_608,
        "capabilities" =>
          GuestMessage.value(%{"copied" => true, "scoped_buffer" => true, "serial" => true})
      })

    reply = Map.merge(packet, %{"kind" => "reply", "status" => "ok", "body" => body})
    bytes = Frame.encode(reply)
    token = make_ref()

    s = %{
      s
      | packet: packet,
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

    session = %{
      "worker_id" => "worker",
      "authority_epoch" => id("2"),
      "domain_epoch" => id("3"),
      "session_id" => id("5"),
      "incarnation_id" => id("6")
    }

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
        "body" => Map.put(s.packet["body"], "lease_ms", 3000)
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
    identity = %{
      id: <<1::128>>,
      incarnation: <<2::128>>,
      attachment_epoch: 1,
      namespace: <<3::128>>,
      host: <<4::128>>
    }

    s = %{base() | phase: :ready, acquired: true, facts: %{identity: identity}}

    for facts <- [
          nil,
          %{
            identity: %{identity | incarnation: <<9::128>>},
            freshness: :authoritative,
            containment_actual: :group
          }
        ] do
      {next, effects} = step(s, {:custody, {:observation, 1, 1, facts}})
      assert next.phase == :closing
      assert Enum.any?(effects, &match?({:custody, _, :kill, _, _}, &1))
    end
  end
end
