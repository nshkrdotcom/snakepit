defmodule Snakepit.Pool.Inbox do
  @moduledoc false
  alias Snakepit.Core.Inbox, as: Policy

  # One owner-issued wake per cell. A dead sender's envelope can be replaced
  # until take, but its wake cannot be duplicated or cross into the next use.
  def new(count) when is_integer(count) and count > 0 do
    table = :ets.new(:inbox, [:set, :public, write_concurrency: true])
    for i <- 0..(count - 1), do: release(table, i)
    {table, count}
  end

  # A locator lives exactly as long as its owner, including unnamed endpoints.
  def install(module, count) do
    inbox = new(count)
    Process.put(module, inbox)
    inbox
  end

  def call(server, module, message, deadline) do
    with pid when is_pid(pid) and node(pid) == node() <- GenServer.whereis(server),
         {_, {_, _} = inbox} <- :erlang.process_info(pid, {:dictionary, module}) do
      ref = :erlang.monitor(:process, pid, [{:alias, :demonitor}])

      try do
        if post(inbox, {ref, message}) do
          receive do
            {[:alias | ^ref], answer} -> {:reply, answer}
            {:DOWN, ^ref, _, _, _} -> {:lost, :authority_down}
          after
            max(0, deadline - System.monotonic_time(:millisecond)) -> {:lost, :deadline_exceeded}
          end
        else
          :full
        end
      after
        Process.demonitor(ref, [:flush])
      end
    else
      _ -> :unavailable
    end
  end

  def accept({table, _} = inbox, slot, wake, state, handle) do
    case take(inbox, slot, wake) do
      {owner, {ref, message}} ->
        release(table, slot)
        from = {owner, [:alias | ref]}

        case handle.(message, from, state) do
          {:reply, result, next} ->
            GenServer.reply(from, result)
            {:noreply, next}

          other ->
            other
        end

      nil ->
        {:noreply, state}
    end
  end

  def release(table, i), do: :ets.insert(table, {i, {:erlang.alias([:reply]), nil}, nil})

  def post(inbox, message), do: try_post(inbox, message) == :accepted

  # Absence is a liveness fact; occupancy only means another caller owns a cell.
  def try_post({table, count}, message) when is_integer(count) and count > 0 do
    first = :erlang.phash2(self(), count)

    if :ets.info(table) == :undefined do
      :unavailable
    else
      accepted =
        Enum.any?(Policy.slots(count, first), &post_at(table, &1, message))

      if accepted, do: :accepted, else: :busy
    end
  rescue
    ArgumentError -> :unavailable
  end

  def try_post(_, _), do: :unavailable

  defp post_at(table, i, message) do
    with {wake, owner} = prior <- :ets.lookup_element(table, i, 2, nil),
         alive = is_pid(owner) and Process.alive?(owner),
         {:replace, cell, value} <- Policy.claim(prior, alive, self(), message),
         row = {i, cell, value},
         1 <- :ets.select_replace(table, [{{i, prior, :_}, [], [{:const, row}]}]) do
      send(wake, {:inbox, i, wake})
      true
    else
      _ -> false
    end
  end

  def owns?({table, _}, slot, wake) do
    Policy.owns?(:ets.lookup_element(table, slot, 2, nil), wake)
  rescue
    ArgumentError -> false
  end

  def take({table, _}, i, wake) do
    with {^wake, owner} when is_pid(owner) <- :ets.lookup_element(table, i, 2, nil),
         [{^i, {^wake, caller}, message}] when is_pid(caller) <- :ets.take(table, i) do
      {caller, message}
    else
      _ -> nil
    end
  end
end
