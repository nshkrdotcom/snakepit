defmodule Snakepit.Direct do
  @moduledoc """
  Supply an explicit custody provider and its settings to start_link/2.
  A supervised connection uses the host-provided supervisor.
  """
  alias Snakepit.Core.{
    Catalog,
    Contract,
    Deployment,
    Error,
    Executor,
    Outcome,
    Request,
    Settlement,
    Target
  }

  alias Snakepit.Direct.Profiles
  alias Snakepit.Worker.{ClientRoute, Guest, Instance}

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
           catalog: %Catalog{} = catalog,
           digest: digest,
           release: release
         } = profile
       ) do
    env = Map.get(profile, :env, %{})

    valid =
      Map.keys(profile) -- [:id, :exe, :argv, :env, :catalog, :digest, :release, :channel] == [] and
        Contract.id?(id) and (is_nil(exe) or text?(exe)) and
        launch_inputs?(argv, env) and
        catalog?(digest, release, catalog)

    if valid, do: :ok, else: {:error, Error.new(:invalid_profile)}
  end

  defp launch_profile(_), do: {:error, Error.new(:invalid_profile)}

  defp launch_inputs?(argv, env) do
    is_list(argv) and length(argv) <= 4096 and Enum.all?(argv, &text?/1) and
      is_map(env) and map_size(env) <= 4096 and
      Enum.all?(env, fn {k, v} -> text?(k) and text?(v) end)
  end

  defp catalog?(digest, release, catalog) do
    digest?(digest) and digest?(release) and catalog.id == release and
      match?(
        {:ok, _},
        Catalog.new(
          catalog.id,
          catalog.deployment_id,
          Map.values(catalog.entries)
        )
      )
  end

  defp digest?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  defp text?(value),
    do: is_binary(value) and String.valid?(value) and not String.contains?(value, <<0>>)

  defp channel(:stdio), do: :ok

  defp channel(:local) do
    if Snakepit.Carrier.LocalSocket.available?(),
      do: :ok,
      else: {:error, Error.new(:invalid_channel)}
  end

  defp channel({:local, path}) when is_binary(path) do
    if Path.type(path) == :absolute and File.regular?(path),
      do: :ok,
      else: {:error, Error.new(:invalid_channel)}
  end

  defp channel({:carrier, module, spec}) do
    if Snakepit.Carrier.valid?(module, spec),
      do: :ok,
      else: {:error, Error.new(:invalid_channel)}
  end

  defp channel(_), do: {:error, Error.new(:invalid_channel)}

  defdelegate member(pid), to: Guest

  def context(pid) do
    with {:ok, target, options} <- Guest.context(pid),
         do: {:ok, target, Guest, options}
  end

  def plan(opts) when is_list(opts) do
    with true <-
           Keyword.keyword?(opts) and
             length(Keyword.keys(opts)) == length(Enum.uniq(Keyword.keys(opts))),
         true <- Enum.all?(Keyword.keys(opts), &(&1 in @keys)) do
      Profiles.plan(opts, Keyword.get_lazy(opts, :id, &identity/0))
    else
      false -> {:error, Error.new(:invalid_deployment)}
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
    with {:ok, plan} <- plan(opts),
         opts = Keyword.merge(opts, transport: plan.transport, custody: plan.custody),
         profile = Keyword.get(opts, :session_profile, :serial),
         :ok <- validate_profile(profile, plan, opts),
         :ok <- validate_admission(plan.shape, opts),
         :ok <- validate_owner(plan, opts) do
      if profile == :multiplex,
        do: ClientRoute.connect(supervisor, plan, opts),
        else: acquire(plan, supervisor, opts)
    end
  end

  defp validate_profile(profile, plan, opts) do
    cond do
      profile not in [:serial, :multiplex] or Keyword.get(opts, :continuity, :pinned) != :pinned ->
        {:error, Error.new(:invalid_deployment)}

      profile == :multiplex and not Code.ensure_loaded?(ClientRoute) ->
        Error.deferred("worker.client_route")

      profile == :multiplex and plan.shape != :endpoint ->
        {:error, Error.new(:invalid_deployment)}

      {plan.custody, plan.shape, opts[:owner]} == {:sub_direct, :endpoint, nil} ->
        {:error, Error.new(:linked_profile_required)}

      true ->
        :ok
    end
  end

  defp validate_admission(shape, opts) do
    mode = Keyword.get(opts, :admission_mode, :contract_bound)
    policy = opts[:admission_policy]

    cond do
      policy != nil and not is_function(policy, 3) ->
        {:error, Error.new(:admission_denied)}

      mode not in [:contract_bound, :trusted_dynamic, :named_service] ->
        {:error, Error.new(:invalid_admission_mode)}

      {shape, policy} == {:endpoint, nil} and mode != :trusted_dynamic ->
        {:error, Error.new(:admission_denied)}

      {shape, mode} == {:endpoint, :contract_bound} and not match?(%Catalog{}, opts[:catalog]) ->
        {:error, Error.new(:missing_catalog)}

      true ->
        :ok
    end
  end

  defp validate_owner(plan, opts) do
    if plan.driver == :owner and plan.custody != :sub_direct and is_nil(opts[:owner]),
      do: {:error, Error.new(:missing_owner)},
      else: :ok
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
      case Instance.pin(plan, pid, opts) do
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
      Settlement.resolve(request, {:ok, outcome})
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
      do: ClientRoute.await_ready(route, timeout_ms)

  def await_ready(pid, timeout) when is_pid(pid),
    do: Guest.await_ready(pid, timeout)

  def stop(pid) when is_pid(pid), do: Guest.stop(pid)
  def stop(%__MODULE__{instance: nil}), do: :ok

  def stop(%__MODULE__{} = client),
    do: DynamicSupervisor.terminate_child(client.supervisor, client.instance)

  defp identity, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
end
