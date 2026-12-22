defmodule Snakepit.Direct do
  @moduledoc """
  Use start_link/1 for linked custody or start_link/2 with explicit Independent custody.
  A supervised connection uses the host-provided supervisor.
  """
  alias Snakepit.Core.{Deployment, Error, Executor, Outcome, Request, Target}
  alias Snakepit.Worker.Instance

  @keys ~w(session_profile continuity needs id authority transport custody owner backend catalog principal_resolver admission_policy admission_mode binding binding_options bootstrap executable argv spawn_options containment)a
  @enforce_keys [:target, :executor, :executor_options]
  defstruct @enforce_keys ++ [:supervisor, :instance]
  @type t :: %__MODULE__{}

  @independent Snakepit.Sub.Independent
  @store Snakepit.Managed.Intent

  def start_link(profile), do: start_link(profile, :linked)

  def start_link(profile, :linked) do
    p = Map.merge(profile, %{containment: Snakepit.Sub.Binding.containment(), ttl: nil})
    Snakepit.Worker.Stdio.start_link(p, Snakepit.Sub.Binding)
  end

  def start_link(profile, custody) do
    if Code.ensure_loaded?(@store) and Code.ensure_loaded?(@independent) and
         apply(@independent, :valid?, [custody]) do
      p =
        Map.merge(profile, %{
          containment: custody.containment,
          ttl: Map.get(custody, :lease_ms, 30000),
          custody: custody,
          store: @store,
          provider: @independent
        })

      Snakepit.Worker.Stdio.start_link(p, Snakepit.Sub.Binding)
    else
      {:error, Error.new(:invalid_custody)}
    end
  end

  def reclaim(custody) do
    if Code.ensure_loaded?(@store) and Code.ensure_loaded?(@independent),
      do: apply(@independent, :reclaim, [custody, @store]),
      else: {:error, Error.new(:invalid_custody)}
  end

  def context(pid) do
    with {:ok, target, options} <- Snakepit.Worker.Stdio.context(pid),
         do: {:ok, target, Snakepit.Worker.Stdio, options}
  end

  def plan(opts) when is_list(opts) do
    with true <-
           Keyword.keyword?(opts) and
             length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))),
         true <- Enum.all?(Keyword.keys(opts), &(&1 in @keys)) do
      Snakepit.Direct.Profiles.plan(opts, Keyword.get_lazy(opts, :id, &identity/0))
    else
      false -> {:error, Error.new(:invalid_deployment)}
      error -> error
    end
  end

  def plan(_), do: {:error, Error.new(:invalid_deployment)}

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
    with {:ok, plan} <- plan(opts) do
      opts = Keyword.merge(opts, transport: plan.transport, custody: plan.custody)
      profile = Keyword.get(opts, :session_profile, :serial)
      continuity = Keyword.get(opts, :continuity, :pinned)

      cond do
        profile not in [:serial, :multiplex] or continuity != :pinned ->
          {:error, Error.new(:invalid_deployment)}

        profile == :multiplex and
            not Code.ensure_loaded?(Snakepit.Worker.ClientRoute) ->
          Error.deferred("worker.client_route")

        profile == :multiplex and plan.shape != :endpoint ->
          {:error, Error.new(:invalid_deployment)}

        plan.custody == :sub_direct and plan.shape == :endpoint and is_nil(opts[:owner]) ->
          {:error, Error.new(:linked_profile_required)}

        opts[:admission_policy] != nil and not is_function(opts[:admission_policy], 3) ->
          {:error, Error.new(:admission_denied)}

        Keyword.get(opts, :admission_mode, :contract_bound) not in [
          :contract_bound,
          :trusted_dynamic,
          :named_service
        ] ->
          {:error, Error.new(:invalid_admission_mode)}

        plan.shape == :endpoint and
          Keyword.get(opts, :admission_mode, :contract_bound) != :trusted_dynamic and
            not is_function(opts[:admission_policy], 3) ->
          {:error, Error.new(:admission_denied)}

        plan.shape == :endpoint and
          Keyword.get(opts, :admission_mode, :contract_bound) == :contract_bound and
            not match?(%Snakepit.Core.Catalog{}, opts[:catalog]) ->
          {:error, Error.new(:missing_catalog)}

        plan.driver == :owner and plan.custody != :sub_direct and is_nil(opts[:owner]) ->
          {:error, Error.new(:missing_owner)}

        true ->
          if profile == :multiplex,
            do: apply(Snakepit.Worker.ClientRoute, :connect, [supervisor, plan, opts]),
            else: acquire(plan, supervisor, opts)
      end
    end
  end

  defp acquire(%Deployment{shape: shape} = plan, _, opts) when shape in [:local, :one_shot] do
    default = if plan.transport == :cli, do: Snakepit.Sub.CLI
    backend = Keyword.get(opts, :backend, default)
    target = %Target{authority_id: plan.authority, selector: {:backend, plan.id}}

    if is_atom(backend) and Code.ensure_loaded?(backend) and
         function_exported?(backend, :prepare, 2) do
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
          {:ok,
           %__MODULE__{
             supervisor: supervisor,
             instance: pid,
             target: target,
             executor: route[:executor],
             executor_options: route[:executor_options]
           }}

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
    with :ok <- Request.ingress(request),
         :ok <- Executor.admit_shape(executor.module_info(:exports), request) do
      outcome = executor.invoke(client.target, request, client.executor_options)
      Snakepit.Core.Settlement.resolve(request, {:ok, outcome})
    else
      {:error, error} -> Outcome.rejected(request, error)
    end
  rescue
    _ -> Outcome.unknown(request, :executor_failed)
  catch
    _, _ -> Outcome.unknown(request, :executor_lost)
  end

  @doc "Wait for authenticated readiness of a replaceable route without submitting work."
  def await_ready(%__MODULE__{instance: route}, timeout_ms)
      when is_pid(route) and
             is_integer(timeout_ms) and timeout_ms > 0,
      do: apply(Snakepit.Worker.ClientRoute, :await_ready, [route, timeout_ms])

  def await_ready(pid, timeout) when is_pid(pid),
    do: Snakepit.Worker.Stdio.await_ready(pid, timeout)

  def stop(pid) when is_pid(pid), do: Snakepit.Worker.Stdio.stop(pid)
  def stop(%__MODULE__{instance: nil}), do: :ok

  def stop(%__MODULE__{} = client),
    do: DynamicSupervisor.terminate_child(client.supervisor, client.instance)

  defp identity, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
end
