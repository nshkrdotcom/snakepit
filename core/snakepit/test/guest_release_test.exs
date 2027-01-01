defmodule Snakepit.Worker.Guest.ReleaseTest do
  use ExUnit.Case, async: true

  alias Snakepit.Core.{
    Frame,
    GuestMessage,
    Handle,
    Operation,
    Outcome,
    Request,
    Scope,
    Target,
    Trace
  }

  alias Snakepit.Worker.Guest.State
  alias Snakepit.Test.GuestFixture, as: Fixture
  defp hex(i), do: Base.encode16(<<i::128>>, case: :lower)

  defp step(s, event),
    do:
      State.step(
        s,
        {:input, event, Enum.map(1..32, fn _ -> make_ref() end),
         %{packet: hex(10), scope: hex(11), write: <<12::128>>}},
        1
      )

  defp fixture do
    scope = %Scope{
      authority_id: "authority",
      authority_epoch: hex(1),
      domain_id: "worker",
      domain_epoch: hex(2),
      id: hex(3),
      owner_id: "owner"
    }

    handles =
      for i <- 1..32,
          do: %Handle{
            authority_id: scope.authority_id,
            authority_epoch: scope.authority_epoch,
            domain_id: scope.domain_id,
            domain_epoch: scope.domain_epoch,
            scope_id: scope.id,
            scope_generation: scope.generation,
            owner_id: scope.owner_id,
            id: hex(i + 20),
            kind: "buffer"
          }

    s =
      State.new(
        %{id: "worker", containment: :group, ttl: nil, catalog: nil},
        %{
          target: %Target{authority_id: "authority", selector: {:worker, "worker"}},
          sid: <<1::128>>,
          hello: Fixture.hello()
        },
        0
      )

    s = %{
      s
      | phase: :ready,
        scopes: %{scope.id => %{scope: scope, owner: self(), monitor: make_ref()}},
        guest_grant: Fixture.grant(),
        selected_limits: GuestMessage.limits(),
        session: %{
          "worker_id" => "worker",
          "authority_id" => "authority",
          "custody_ref" => nil,
          "authority_epoch" => hex(1),
          "domain_epoch" => hex(2),
          "session_id" => hex(4),
          "incarnation_id" => hex(2)
        },
        handles: Map.new(handles, &{&1.id, &1})
    }

    {s, handles}
  end

  defp request(scope, handles),
    do: %Request{
      request_id: hex(6),
      attempt_id: hex(7),
      budget_ms: 100,
      scope: scope,
      trace: %Trace{trace_id: hex(8), span_id: String.duplicate("9", 16)},
      operation: %Operation{namespace: "snakepit.resource", name: "release", payload: handles}
    }

  test "zero one two and full release batches are staged before one terminal mutation" do
    for count <- [0, 1, 2, 32] do
      {s, handles} = fixture()
      selected = Enum.take(handles, count)
      request = request(s.scopes[hex(3)].scope, selected)
      {offered, effects} = step(s, {:offer, self(), make_ref(), request, 100, true})
      assert offered.handles == s.handles

      assert [{:prepare, prepare, _, proposed, inventory}] =
               Enum.filter(effects, &match?({:prepare, _, _, _, _}, &1))

      refute Enum.any?(effects, &match?({:encode, _, _}, &1))
      assert inventory == s.handles
      assert {:ok, prepared} = Snakepit.Core.Authority.prepare(nil, proposed, inventory)
      {offered, effects} = step(offered, {:prepared, prepare, {:ok, prepared}})
      assert [{:encode, _, packet}] = Enum.filter(effects, &match?({:encode, _, _}, &1))
      assert length(packet["body"]["request"]["operation"]["payload"]["value"]) == count
      sent = packet["body"]["request"]

      outcome =
        Map.take(sent, ~w(request_id attempt_id trace))
        |> Map.merge(%{
          "status" => "completed",
          "worker" => nil,
          "value" => GuestMessage.value(nil),
          "error" => nil,
          "result_validity" => "unchecked",
          "resource_safety" => "unassessed"
        })

      bytes =
        Frame.encode(
          Map.merge(packet, %{
            "kind" => "reply",
            "status" => "ok",
            "body" => %{"fence" => offered.session, "outcome" => outcome}
          })
        )

      token = make_ref()

      terminal = %{
        offered
        | active: %{offered.active | dispatched: true},
          reading: MapSet.new([:stdout]),
          pending: %{token => %{command: {:read, :stdout, 0, 131_072}, accepted: true}}
      }

      {done, effects} =
        step(
          terminal,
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
        )

      assert map_size(done.handles) == 32 - count
      assert %{delivery_status: :completed, execution_status: :completed} = done.recent_attempt

      assert Enum.any?(
               effects,
               &match?({:deliver, _, %Outcome{status: :completed, value: nil}}, &1)
             )

      refute Map.has_key?(done.recent_attempt, :value)
    end
  end

  test "duplicate mixed-fence oversized and invalid-last batches mutate nothing" do
    {s, handles} = fixture()
    [one, two | _] = handles

    for invalid <- [
          [one, one],
          [one, %{two | owner_id: "other"}],
          handles ++ [one],
          [one, %{two | id: hex(999)}]
        ] do
      {next, effects} =
        step(s, {:offer, self(), make_ref(), request(s.scopes[hex(3)].scope, invalid), 100, true})

      assert next.handles == s.handles
      assert next.active == nil
      refute Enum.any?(effects, &match?({:encode, _, _}, &1))
      assert Enum.any?(effects, &match?({:deliver, _, %Outcome{status: :rejected}}, &1))
    end
  end
end
