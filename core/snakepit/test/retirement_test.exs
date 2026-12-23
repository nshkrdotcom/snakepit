defmodule Snakepit.RetirementTest do
  use ExUnit.Case, async: true
  alias Snakepit.Worker.Guest

  test "stop during start owns the only kill and late tickets cannot restart cleanup" do
    {:ok, initial, _} = Guest.init({%{id: "stopping"}, __MODULE__})
    state = %{initial | ref: []}

    assert {:noreply, closing} = Guest.handle_call(:stop, {self(), make_ref()}, state)
    assert closing.ref == [:kill]

    for tag <- [:start, :reconcile_start, :close_stdin, {:ack_monitor, make_ref(), 1}] do
      assert {:noreply, ^closing} = Guest.handle_info({:sub_reply, tag, {:error, :busy}}, closing)
    end

    assert {:noreply, waiting} = Guest.handle_info({:sub_reply, :kill, :ok}, closing)
    assert waiting.ref == [{:wait, :final}, :kill]
  end

  test "a completed publication holds its Pool grant through the guest renewal receipt" do
    alias Snakepit.{Core.PG2, Inbox}
    now = System.monotonic_time(:millisecond)
    {:ok, initial, _} = Guest.init({%{id: "leased", ttl: 30000, reserve_ms: 100}, __MODULE__})
    assert Inbox.post(initial.table, :offer)
    assert_receive {:inbox, 0, wake}
    {_, :offer} = Inbox.take(initial.table, 0, wake)
    token = make_ref()
    ticket = make_ref()

    lease = %{
      seq: 1,
      pending: true,
      due: false,
      until: now + 10000,
      expiry: initial.timer,
      hard: now + 60000
    }

    s = %{
      initial
      | ref: [],
        phase: :ready,
        session: %{},
        sent_at: now,
        lease: lease,
        reservation: %{pool: self(), ticket: ticket},
        caller_monitor: Process.monitor(self()),
        active: {token, nil, :publication, self(), nil}
    }

    assert {:noreply, due} =
             Guest.handle_info({:sub_reply, {:renew, 1}, {:ok, %{"remaining_ms" => 30000}}}, s)

    assert {:reply, :ok, renewing} =
             Guest.handle_call({:confirm_publication, token}, {self(), make_ref()}, due)

    refute Inbox.post(s.table, :too_early)
    refute_received {:disposition, ^ticket, _, _}
    packet = renewing.packet

    response =
      Map.merge(packet, %{
        "kind" => "reply",
        "status" => "ok",
        "body" => Map.put(packet["body"], "lease_ms", 30000)
      })

    bytes = PG2.encode(response)
    result = {:ok, %{cursor: 0, next_cursor: byte_size(bytes), gap: nil, data: bytes}}

    assert {:noreply, %{lease: %{seq: 2}, packet: nil}} =
             Guest.handle_info({:sub_reply, {:read, :stdout, 0, 65536}, result}, renewing)

    assert_received {:disposition, ^ticket, _, :resolved}
    assert Inbox.post(s.table, :ready)
  end

  def submit(commands, command, _, _), do: {:ok, [command | commands]}
  def receive_reply(ref, {:sub_reply, tag, result}), do: {:ok, tag, result, ref}
end
