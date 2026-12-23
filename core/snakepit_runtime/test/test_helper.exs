ExUnit.start()

defmodule LifecycleBarrier do
  def await(server, phase) do
    pid = GenServer.whereis(server)
    tag = make_ref()

    observer = fn parent, event, _ ->
      case event do
        {:noreply, %{phase: ^phase}} -> send(parent, tag)
        _ -> :ok
      end

      parent
    end

    :ok = :sys.install(pid, {observer, self()})

    try do
      case Snakepit.Worker.Lifecycle.status(pid).phase do
        ^phase ->
          phase

        _ ->
          receive do
            ^tag -> Snakepit.Worker.Lifecycle.status(pid).phase
          after
            2000 -> raise "missing lifecycle transition to #{phase}"
          end
      end
    after
      :sys.remove(pid, observer)
    end
  end
end
