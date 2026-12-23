defmodule Snakepit.RetirementTest do
  use ExUnit.Case, async: true
  alias Snakepit.Worker.Guest

  test "stop during start owns the only kill and late tickets cannot restart cleanup" do
    state = %{
      adapter: __MODULE__,
      ref: [],
      phase: :starting,
      stop: nil,
      active: nil,
      packet: nil,
      monitor: nil,
      notice: nil,
      output: "",
      timer: nil,
      trace: nil,
      at: nil,
      generation: 0
    }

    assert {:noreply, closing} = Guest.handle_call(:stop, {self(), make_ref()}, state)
    assert closing.ref == [:kill]

    for tag <- [:start, :reconcile_start, :close_stdin, {:ack_monitor, make_ref(), 1}] do
      assert {:noreply, ^closing} = Guest.handle_info({:sub_reply, tag, {:error, :busy}}, closing)
    end

    assert {:noreply, waiting} = Guest.handle_info({:sub_reply, :kill, :ok}, closing)
    assert waiting.ref == [{:wait, :final}, :kill]
  end

  def submit(commands, command, _, _), do: {:ok, [command | commands]}
  def receive_reply(ref, {:sub_reply, tag, result}), do: {:ok, tag, result, ref}
end
