defmodule Snakepit.Worker.Lifecycle.Effects do
  @moduledoc false

  # Retained by the stable host child specification, including across controller
  # restarts. Result, deadline and controller loss never release a live worker.
  def new(parent) when is_pid(parent) do
    gate = :atomics.new(1, signed: false)
    owner = spawn(fn -> loop(gate, Process.monitor(parent), nil, false) end)
    {__MODULE__, owner, gate}
  end

  def submit({__MODULE__, owner, gate}, controller, token, work)
      when is_pid(controller) and is_reference(token) and is_function(work, 0) do
    if Process.alive?(owner) and :atomics.compare_exchange(gate, 1, 0, 1) == :ok do
      send(owner, {:effect, controller, token, work})
      :ok
    else
      {:error, :effect_pending}
    end
  end

  def pending?({__MODULE__, _owner, gate}), do: :atomics.get(gate, 1) != 0

  def available?({__MODULE__, owner, gate}),
    do: Process.alive?(owner) and :atomics.get(gate, 1) == 0

  defp loop(gate, parent, active, parent_down) do
    receive do
      {:effect, controller, token, work} when is_nil(active) and not parent_down ->
        owner = self()

        {worker, monitor} =
          spawn_monitor(fn ->
            result =
              try do
                work.()
              rescue
                _ -> {:effect_failed, :exception}
              catch
                _, _ -> {:effect_failed, :exit}
              end

            send(owner, {:result, self(), token, result})
          end)

        send(controller, {:lifecycle_effect_started, token, worker})

        loop(
          gate,
          parent,
          %{worker: worker, monitor: monitor, controller: controller, token: token, result: nil},
          parent_down
        )

      {:effect, controller, token, _} ->
        send(controller, {:lifecycle_effect_refused, token})
        loop(gate, parent, active, parent_down)

      {:result, worker, token, result} when not is_nil(active) ->
        if worker == active.worker and token == active.token,
          do: loop(gate, parent, %{active | result: result}, parent_down),
          else: loop(gate, parent, active, parent_down)

      {:DOWN, monitor, :process, worker, reason} when not is_nil(active) ->
        cond do
          monitor == active.monitor and worker == active.worker ->
            :atomics.put(gate, 1, if(parent_down, do: 1, else: 0))

            send(
              active.controller,
              {:lifecycle_effect_complete, active.token, worker, reason, active.result}
            )

            if parent_down, do: :ok, else: loop(gate, parent, nil, false)

          monitor == parent ->
            loop(gate, parent, active, true)

          true ->
            loop(gate, parent, active, parent_down)
        end

      {:DOWN, ^parent, :process, _, _} ->
        :atomics.put(gate, 1, 1)
        :ok

      _ ->
        loop(gate, parent, active, parent_down)
    end
  end
end
