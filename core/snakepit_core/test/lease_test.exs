defmodule Snakepit.Core.LeaseTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.Lease

  test "identity, duplicate, sequence and expiry fences" do
    s = %{session: "session", until: 500, ttl: 500, seq: 4, call: "old"}
    assert {:ok, %{until: 999} = next, receipt} = Lease.renew(s, "session", 5, "new", 499)
    assert {:ok, ^next, ^receipt} = Lease.renew(next, "session", 5, "new", 998)
    assert {:error, :sequence} = Lease.renew(next, "session", 5, "other", 998)
    assert {:error, :expired} = Lease.renew(next, "session", 6, "later", 999)
    assert {:error, :stale} = Lease.renew(next, "other", 6, "later", 998)
    assert {:error, :linked} = Lease.renew(:linked, "session", 1, "new", 0)
  end
end
