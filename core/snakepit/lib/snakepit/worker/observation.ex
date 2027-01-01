defmodule Snakepit.Worker.Observation do
  @moduledoc """
  Lossy diagnostics with one charged callback owner per preparing host process.

  No callback runs in the execution, custody or scheduling control owner. There
  is one accepted notification, including a running callback, and no queue. A
  blocked callback retains that slot and its original worker; later events are
  dropped. Callback completion, owner loss and worker termination never create
  an execution or cleanup receipt. A dead diagnostic worker is not replaced.
  """
  @key {__MODULE__, :owner}
  @metadata ~w(worker_id admission readiness status reason request_id attempt_id call_id delivery_seq session_id incarnation_id knowledge_revision execution_status result_validity resource_safety delivery_status)a

  @doc "Prepare once in a stable host/supervisor; retain this lane in restarted child specifications."
  def prepare(nil), do: nil

  def prepare({:snakepit_diagnostic, worker, gate} = lane)
      when is_pid(worker) and is_reference(gate), do: lane

  def prepare(sink) when is_function(sink, 3) do
    {worker, gate, original} = owner(sink)
    if sink === original, do: {:snakepit_diagnostic, worker, gate}, else: nil
  end

  def prepare(_), do: nil

  def emit(nil, _, _, _), do: :ok

  def emit(sink, event, measurements, metadata) when is_function(sink, 3) do
    emit(prepare(sink), event, measurements, metadata)
  end

  def emit({:snakepit_diagnostic, worker, gate}, event, measurements, metadata) do
    if bounded?(event, measurements, metadata) do
      if Process.alive?(worker) and :atomics.compare_exchange(gate, 1, 0, 1) == :ok do
        :atomics.add(gate, 2, 1)
        send(worker, {:observation, event, measurements, metadata})
      else
        :atomics.add(gate, 3, 1)
      end
    end

    :ok
  end

  def emit(_, _, _, _), do: :ok

  @doc false
  def snapshot do
    case Process.get(@key) do
      nil ->
        %{capacity: 1, workers: 0, outstanding: 0, accepted: 0, dropped: 0, completed: 0}

      {worker, gate, _} ->
        %{
          capacity: 1,
          workers: if(Process.alive?(worker), do: 1, else: 0),
          outstanding: :atomics.get(gate, 1),
          accepted: :atomics.get(gate, 2),
          dropped: :atomics.get(gate, 3),
          completed: :atomics.get(gate, 4)
        }
    end
  end

  @doc false
  def snapshot({:snakepit_diagnostic, worker, gate}),
    do: %{
      capacity: 1,
      workers: if(Process.alive?(worker), do: 1, else: 0),
      outstanding: :atomics.get(gate, 1),
      accepted: :atomics.get(gate, 2),
      dropped: :atomics.get(gate, 3),
      completed: :atomics.get(gate, 4)
    }

  def snapshot(_),
    do: %{capacity: 1, workers: 0, outstanding: 0, accepted: 0, dropped: 0, completed: 0}

  defp owner(sink) do
    case Process.get(@key) do
      nil ->
        parent = self()
        gate = :atomics.new(4, signed: false)
        worker = spawn(fn -> loop(sink, gate, Process.monitor(parent)) end)
        entry = {worker, gate, sink}
        Process.put(@key, entry)
        entry

      entry ->
        entry
    end
  end

  defp loop(sink, gate, monitor) do
    receive do
      {:observation, event, measurements, metadata} ->
        try do
          sink.(event, measurements, metadata)
        rescue
          _ -> :ok
        catch
          _, _ -> :ok
        end

        # Only the actual return from the callback frees its bounded slot.
        :atomics.add(gate, 4, 1)
        :atomics.put(gate, 1, 0)
        loop(sink, gate, monitor)

      {:DOWN, ^monitor, :process, _, _} ->
        :atomics.put(gate, 1, 1)
        :ok
    end
  end

  defp bounded?(event, measurements, metadata) do
    is_list(event) and length(event) in 1..8 and Enum.all?(event, &is_atom/1) and
      is_map(measurements) and map_size(measurements) <= 16 and
      Enum.all?(measurements, fn {key, value} -> is_atom(key) and is_number(value) end) and
      is_map(metadata) and map_size(metadata) <= 32 and
      Enum.all?(metadata, fn {key, value} ->
        key in @metadata and
          (is_atom(value) or is_integer(value) or
             (is_binary(value) and byte_size(value) <= 256))
      end)
  end
end
