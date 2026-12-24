defmodule Snakepit.Direct do
  @moduledoc """
  Supply an explicit custody provider and its settings to start_link/2.
  A supervised connection uses the host-provided supervisor.
  """
  alias Snakepit.Core.{Deployment, Error, Executor, Outcome, Request, Target}
  alias Snakepit.Worker.Instance

  @keys ~w(session_profile continuity needs id authority transport custody owner backend catalog principal_resolver admission_policy admission_mode binding binding_options bootstrap executable argv spawn_options containment)a
  @enforce_keys [:target, :executor, :executor_options]
  defstruct @enforce_keys ++ [:supervisor, :instance]
  @type t :: %__MODULE__{}

  def start_link(profile, %{provider: provider} = custody) do
    with :ok <- launch_profile(profile),
         :ok <- provider(provider, :launch, 2),
         :ok <- channel(Map.get(profile, :channel, :stdio)) do
      provider.launch(profile, Map.delete(custody, :provider))
    end
  end

  def start_link(_, _), do: {:error, Error.new(:invalid_custody)}

  def reclaim(%{provider: provider} = custody) do
    with :ok <- provider(provider, :reclaim, 1),
         do: provider.reclaim(Map.delete(custody, :provider))
  end

  def reclaim(_), do: {:error, Error.new(:invalid_custody)}

  defp provider(module, callback, arity) do
    cond do
      not is_atom(module) or module in [nil, true, false] or not Code.ensure_loaded?(module) ->
        {:error, Error.new(:invalid_custody)}

      not function_exported?(module, callback, arity) ->
        {:error, Error.new(:unsupported, "Custody provider does not implement this operation")}

      true ->
        :ok
    end
  end

  defp launch_profile(
         %{
           id: id,
           exe: exe,
           argv: argv,
           catalog: %Snakepit.Core.Catalog{} = catalog,
           digest: digest,
           release: release
         } = profile
       ) do
    env = Map.get(profile, :env, %{})

    valid =
      Map.keys(profile) -- [:id, :exe, :argv, :env, :catalog, :digest, :release, :channel] == [] and
        Snakepit.Core.Contract.id?(id) and (is_nil(exe) or text?(exe)) and
        is_list(argv) and length(argv) <= 4096 and Enum.all?(argv, &text?/1) and
        is_map(env) and map_size(env) <= 4096 and
        Enum.all?(env, fn {k, v} -> text?(k) and text?(v) end) and
        digest?(digest) and digest?(release) and catalog.id == release and
        match?(
          {:ok, _},
          Snakepit.Core.Catalog.new(
            catalog.id,
            catalog.deployment_id,
            Map.values(catalog.entries)
          )
        )

    if valid, do: :ok, else: {:error, Error.new(:invalid_profile)}
  end

  defp launch_profile(_), do: {:error, Error.new(:invalid_profile)}
  defp digest?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  defp text?(value),
    do: is_binary(value) and String.valid?(value) and not String.contains?(value, <<0>>)

  defp channel(:stdio), do: :ok

  defp channel({:local, path}) when is_binary(path) do
    if Path.type(path) == :absolute and File.regular?(path),
      do: :ok,
      else: {:error, Error.new(:invalid_channel)}
  end

  defp channel(_), do: {:error, Error.new(:invalid_channel)}

  defdelegate member(pid), to: Snakepit.Worker.Guest

  def context(pid) do
    with {:ok, target, options} <- Snakepit.Worker.Guest.context(pid),
         do: {:ok, target, Snakepit.Worker.Guest, options}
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
    backend = opts[:backend]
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
    do: Snakepit.Worker.Guest.await_ready(pid, timeout)

  def stop(pid) when is_pid(pid), do: Snakepit.Worker.Guest.stop(pid)
  def stop(%__MODULE__{instance: nil}), do: :ok

  def stop(%__MODULE__{} = client),
    do: DynamicSupervisor.terminate_child(client.supervisor, client.instance)

  defp identity, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
end
