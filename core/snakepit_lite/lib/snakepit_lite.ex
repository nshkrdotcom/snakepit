defmodule Snakepit.Lite do
  @moduledoc """
  Bind an operation executor without a process. Only persistent endpoints
  require the Worker project and a caller-owned DynamicSupervisor.
  """
  alias Snakepit.Core.{Deployment, Error, Executor, Outcome, Request, Target}
  alias Snakepit.Worker.Instance

  @keys ~w(id authority transport custody owner backend admission_policy admission_mode binding binding_options bootstrap executable argv spawn_options containment guest)a
  @enforce_keys [:target, :executor, :executor_options]
  defstruct @enforce_keys ++ [:supervisor, :instance]
  @type t :: %__MODULE__{}

  def plan(opts) when is_list(opts) do
    with true <- Keyword.keyword?(opts) and length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))),
         true <- Enum.all?(Keyword.keys(opts), &(&1 in @keys)),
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

  def bind(target, executor, options \\ [])
  def bind(%Target{node: :local} = target, executor, options) do
    with :ok <- Target.validate(target),
         true <- Keyword.keyword?(options) and is_atom(executor) and Code.ensure_loaded?(executor),
         :ok <- Executor.check(executor.module_info(:exports), :invoke) do
      {:ok, %__MODULE__{target: target, executor: executor, executor_options: options}}
    else
      false -> {:error, Error.new(:invalid_executor)}
      error -> error
    end
  end
  def bind(_, _, _), do: {:error, Error.new(:invalid_target)}

  def connect(supervisor, opts) do
    with {:ok, plan} <- plan(opts), do: acquire(plan, supervisor, opts)
  end

  defp acquire(%Deployment{shape: shape} = plan, _, opts) when shape in [:local, :one_shot] do
    default = if shape == :one_shot, do: Snakepit.Sub.CLI
    backend = Keyword.get(opts, :backend, default)
    target = %Target{authority_id: plan.authority, selector: {:backend, plan.id}}

    if is_atom(backend) and Code.ensure_loaded?(backend) and function_exported?(backend, :prepare, 2) do
      with {:ok, options} <- backend.prepare(plan, opts), do: bind(target, backend, options)
    else
      Error.deferred("executor.#{plan.transport}")
    end
  end

  defp acquire(%Deployment{shape: :endpoint} = plan, supervisor, opts) do
    with true <- Code.ensure_loaded?(Instance) and is_nil(opts[:backend]),
         {:ok, pid} <- DynamicSupervisor.start_child(supervisor, {Instance, {plan, opts}}) do
      case apply(Instance, :pin, [plan, pid, opts]) do
        {:ok, target, route} ->
          {:ok, %__MODULE__{supervisor: supervisor, instance: pid, target: target,
                            executor: route[:executor], executor_options: route[:executor_options]}}
        error ->
          DynamicSupervisor.terminate_child(supervisor, pid)
          error
      end
    else
      false -> {:error, Error.new(:invalid_endpoint_configuration)}
      error -> error
    end
  end

  def invoke(%__MODULE__{executor: executor} = client, %Request{} = request) do
    with :ok <- Request.validate(request),
         :ok <- Executor.admit_shape(executor.module_info(:exports), request) do
      outcome = executor.invoke(client.target, request, client.executor_options)
      if Outcome.valid_for?(outcome, request), do: outcome,
        else: Outcome.unknown(request, :invalid_settlement)
    else
      {:error, error} -> Outcome.rejected(request, error)
    end
  rescue
    _ -> Outcome.unknown(request, :executor_failed)
  catch
    _, _ -> Outcome.unknown(request, :executor_lost)
  end

  def stop(%__MODULE__{instance: nil}), do: :ok
  def stop(%__MODULE__{} = client),
    do: DynamicSupervisor.terminate_child(client.supervisor, client.instance)

  defp identity, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
end
