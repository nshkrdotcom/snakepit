defmodule Snakepit.Inbox do
  @moduledoc false

  # One owner-issued wake per cell. A dead sender's envelope can be replaced
  # until take, but its wake cannot be duplicated or cross into the next use.
  def new(count) do
    table = :ets.new(:inbox, [:set, :public, write_concurrency: true])
    for i <- 0..(count - 1), do: release(table, i)
    {table, count}
  end

  def release(table, i), do: :ets.insert(table, {i, {:erlang.alias([:reply]), nil}, nil})

  def post({table, count}, message) do
    first = :erlang.phash2(self(), count)

    Enum.any?(0..(count - 1), fn offset ->
      i = rem(first + offset, count)

      with {wake, owner} = prior <- :ets.lookup_element(table, i, 2, nil),
           true <- is_nil(owner) or not Process.alive?(owner),
           row = {i, {wake, self()}, message},
           1 <- :ets.select_replace(table, [{{i, prior, :_}, [], [{:const, row}]}]) do
        send(wake, {:inbox, i, wake})
        true
      else
        _ -> false
      end
    end)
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
