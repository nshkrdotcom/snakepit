defmodule Snakepit.Sub.Direct do
  @moduledoc """
  Volatile custody effects for a supervised host owner. No RPC or durable
  Lifecycle.Provider implementation. Call from the long-lived owner itself.
  Keep the acquired handle even if observation or peer authentication fails.
  """
  alias Snakepit.Worker.Custody
  alias Sub.Contract.Status
  alias SubCore.Contract.Result

  def acquire(policy, executable, argv, opts) do
    with {:ok, capabilities} <- Sub.capabilities(),
         :ok <- check(policy, capabilities.containment_actual) do
      opts = Keyword.merge(opts, owner: self(), owner_death: :terminate,
                           containment: capabilities.containment_actual)
      Sub.spawn(executable, argv, opts)
    end
  end

  def observe(policy, handle) do
    with {:ok, %Status{} = status} <- Sub.status(handle),
         :ok <- check(policy, status.containment_actual) do
      # Snapshot only. Binding readiness and freshness still need checking.
      {:ok, status}
    end
  end

  defp check(policy, mode) do
    scope = case mode do
      :strong -> :tree
      :root -> :root
      _ -> :unknown
    end

    Custody.check(policy, %{lifetime: :vm_bound, containment: scope, recovery_actions: [:none]})
  end

  def terminate(handle), do: Sub.kill(handle)

  def await_cleanup(handle, timeout) do
    case Sub.wait(handle, scope: :final, timeout: timeout) do
      {:ok, %Result{cleanup: {:confirmed, scope}, containment_actual: scope} = result}
          when scope in [:root, :strong] -> {:confirmed, result}
      evidence -> {:unresolved, evidence}
    end
  end
end
