defmodule Reference.SessionTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  @moduletag :consumer
  alias Snakepit.Core.Session
  alias Snakepit.Core.Session.{Lane, Offer}

  property "P4 a peer may narrow a lane but cannot raise approved capacity or choose another codec" do
    check all(host <- integer(1..8), guest <- integer(1..16)) do
      lane = %Lane{
        id: "main",
        max_in_flight: host,
        max_pending_bytes: 8192,
        affinity: :none,
        on_cancel: :cooperative
      }

      offer = %Offer{
        epoch: "epoch",
        release_id: "release",
        lanes: [lane],
        codecs: ["snakepit.body/3"],
        representations: ["copied"],
        max_frame_bytes: 1024,
        max_pending_bytes: 8192,
        max_items: 8,
        control_bytes: 512
      }

      peer = %{offer | lanes: [%{lane | max_in_flight: guest}]}
      assert {:ok, %{lanes: [selected]}} = Session.negotiate(offer, peer)
      assert selected.max_in_flight == min(host, guest)

      assert {:error, %{code: :incompatible_session}} =
               Session.negotiate(offer, %{peer | codecs: ["unsupported"]})
    end
  end

  test "P4 a stalled lane and cancel acknowledgement cannot block or free a sibling" do
    lanes =
      for id <- ["a", "b"],
          do: %Lane{
            id: id,
            max_in_flight: 1,
            max_pending_bytes: 8192,
            affinity: :none,
            on_cancel: :cooperative
          }

    offer = %Offer{
      epoch: "live",
      release_id: "release",
      lanes: lanes,
      codecs: ["snakepit.body/3"],
      representations: ["copied"],
      attachments: ["raw"],
      max_frame_bytes: 1024,
      max_pending_bytes: 16_384,
      max_items: 8,
      control_bytes: 512
    }

    assert {:ok, selection} = Session.negotiate(offer, offer)
    assert {:ok, state} = Session.start(selection)
    a = %Session.Key{epoch: "live", initiator: :host, stream_id: 1}
    b = %{a | stream_id: 2}
    assert {:ok, state, _} = Session.step(state, {:opened, a, "a", "attempt-a"})
    assert {:ok, state, _} = Session.step(state, {:opened, b, "b", "attempt-b"})
    assert {:ok, state, _} = Session.step(state, {:control, {:credit, a, 1, 4}})

    chunk = %Session.Frame{
      attempt_id: "attempt-a",
      epoch: "live",
      initiator: :host,
      stream_id: 1,
      sequence: 1,
      kind: :attachment,
      payload: "part",
      attachment: %{id: "x", representation: "raw", total_bytes: 8, offset: 0, final: false}
    }

    assert {:ok, state, _} = Session.step(state, {:received, chunk})
    assert {:ok, state, _} = Session.step(state, {:control, {:cancel, a}})
    ack = %{chunk | sequence: 2, kind: :cancel_ack, payload: nil, attachment: nil}
    assert {:ok, state, actions} = Session.step(state, {:received, ack})
    refute {:release_slot, a} in actions

    done = %{
      ack
      | attempt_id: "attempt-b",
        stream_id: 2,
        sequence: 1,
        kind: :terminal,
        payload: "ok"
    }

    assert {:ok, state, _} = Session.step(state, {:received, done})

    assert {:ok, state, actions} =
             Session.step(
               state,
               {:received, %{done | kind: :quiescent, payload: nil, sequence: 2}}
             )

    assert {:release_slot, b} in actions
    refute {:release_slot, a} in actions
    assert {:ok, _, []} = Session.step(state, {:received, %{done | epoch: "retired"}})
  end
end
