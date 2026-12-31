defmodule Snakepit.Core.InboxPolicyTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.Inbox

  test "bounded slot order visits each admitted cell once" do
    for count <- 1..32, first <- 0..(count - 1) do
      slots = Inbox.slots(count, first)
      assert length(slots) == count
      assert hd(slots) == first
      assert Enum.sort(slots) == Enum.to_list(0..(count - 1))
    end
  end

  test "replacement keeps the original wake and respects observed live ownership" do
    assert {:replace, {:wake, :new}, :message} = Inbox.claim({:wake, nil}, false, :new, :message)
    assert :busy = Inbox.claim({:wake, :old}, true, :new, :message)
    assert {:replace, {:wake, :new}, :message} = Inbox.claim({:wake, :old}, false, :new, :message)
    assert :unavailable = Inbox.claim(nil, false, :new, :message)
    assert Inbox.owns?({:wake, :new}, :wake)
    refute Inbox.owns?({:next_wake, :new}, :wake)
    refute Inbox.owns?(nil, :wake)
  end
end
