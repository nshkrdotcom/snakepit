defmodule Snakepit.Pool.InboxTest do
  use ExUnit.Case, async: true
  alias Snakepit.Pool.Inbox

  test "a cell survives a stray wake and delivers its live replacement once" do
    {table, 1} = inbox = Inbox.new(1)
    {wake, nil} = :ets.lookup_element(table, 0, 2)
    assert nil == Inbox.take(inbox, 0, wake)
    {pid, ref} = spawn_monitor(fn -> true = Inbox.post(inbox, :old) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000
    assert Inbox.post(inbox, :current)
    refute Inbox.post(inbox, :extra)
    assert_receive {:inbox, 0, ^wake}
    assert {self(), :current} == Inbox.take(inbox, 0, wake)
    refute_received {:inbox, 0, _}
  end
end
