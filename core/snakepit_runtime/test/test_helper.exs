ExUnit.start()

defmodule LifecycleBarrier do
  alias Snakepit.Worker.Lifecycle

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
      case Lifecycle.status(pid).phase do
        ^phase ->
          phase

        _ ->
          receive do
            ^tag -> Lifecycle.status(pid).phase
          after
            2000 -> raise "missing lifecycle transition to #{phase}"
          end
      end
    after
      :sys.remove(pid, observer)
    end
  end
end
