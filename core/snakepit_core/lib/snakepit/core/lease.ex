defmodule Snakepit.Core.Lease do
  @moduledoc "Pure guest renewal fence. Time is supplied by the local authority."
  def renew(:linked, _, _, _, _), do: {:error, :linked}

  def renew(%{session: session, until: until, ttl: ttl, seq: prev} = s, session, seq, call, now) do
    cond do
      now >= until ->
        {:error, :expired}

      seq == prev and prev > 0 and s.call == call ->
        {:ok, s, s.receipt}

      seq == prev + 1 and seq <= 18_446_744_073_709_551_615 ->
        receipt = %{"renewal_seq" => Integer.to_string(seq), "lease_ms" => ttl}
        {:ok, Map.merge(s, %{seq: seq, call: call, receipt: receipt, until: now + ttl}), receipt}

      true ->
        {:error, :sequence}
    end
  end

  def renew(_, _, _, _, _), do: {:error, :stale}
end
