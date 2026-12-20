defmodule Snakepit.Lite do
  @moduledoc """
  Independent local clients. The caller supplies a DynamicSupervisor.
  A successful connection binds exactly one target and executor. After pinning,
  invocation goes straight to that executor. No per-call routing process.
  """
  alias Snakepit.Core.{Deployment, Error}
  alias Snakepit.Worker.Instance

  @enforce_keys [:supervisor, :instance, :target, :executor, :executor_options]
  defstruct @enforce_keys
  @type t :: %__MODULE__{}

  def plan(opts) when is_list(opts) do
    with true <- Keyword.keyword?(opts) and length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))),
         true <- Keyword.keys(opts) -- ~w(id authority transport custody owner backend binding binding_options
                     bootstrap executable argv spawn_options containment language module_roots)a == [],
         :ok <- supported(opts) do
      Deployment.plan(id: Keyword.get_lazy(opts, :id, &identity/0),
        authority: Keyword.get(opts, :authority, "local"),
        transport: Keyword.get(opts, :transport, :socket),
        custody: Keyword.get(opts, :custody, :sub_direct))
    else
      false -> {:error, Error.new(:invalid_deployment)}
      error -> error
    end
  end
  def plan(_), do: {:error, Error.new(:invalid_deployment)}

  defp supported(opts) do
    case opts[:custody] do
      :sub_independent -> {:error, Error.new(:managed_custody_required)}
      _ -> :ok
    end
  end

  def connect(supervisor, opts) do
    with {:ok, plan} <- plan(opts),
         {:ok, pid} <- DynamicSupervisor.start_child(supervisor, {Instance, {plan, opts}}) do
      case Instance.pin(plan, pid, opts) do
        {:ok, target, route} ->
          {:ok, %__MODULE__{supervisor: supervisor, instance: pid, target: target,
                            executor: route[:executor], executor_options: route[:executor_options]}}
        error ->
          DynamicSupervisor.terminate_child(supervisor, pid)
          error
      end
    end
  end

  def invoke(%__MODULE__{executor: executor} = client, request),
    do: executor.invoke(client.target, request, client.executor_options)

  def stop(%__MODULE__{} = client),
    do: DynamicSupervisor.terminate_child(client.supervisor, client.instance)

  defp identity, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
end
