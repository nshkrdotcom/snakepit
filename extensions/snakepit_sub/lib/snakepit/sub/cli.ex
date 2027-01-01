defmodule Snakepit.Sub.CLI do
  @moduledoc """
  One-shot backend contract. A context owns a command specification, never
  a persistent guest. Each accepted attempt acquires a fresh Sub handle.
  No scope, live references or session Hello. The codec receives portable
  values. It cannot choose the executable or override containment.
  """
  alias Snakepit.Core.{
    Admission,
    Authority,
    Contract,
    Deployment,
    Error,
    Operation,
    Outcome,
    Principal,
    Request,
    Target,
    Value
  }

  @callback argv(Operation.t()) :: {:ok, [binary()]} | {:error, Error.t()}
  @callback decode(SubCore.Contract.Result.t(), binary()) ::
              {:ok, Value.t()} | {:error, Error.t()}

  @behaviour Snakepit.Core.Executor
  def prepare(
        %Deployment{shape: :one_shot, transport: :cli, custody: :sub_direct} = plan,
        options
      ) do
    codec = options[:codec]
    executable = options[:executable]
    arguments = Keyword.get(options, :argv, [])
    spawn_options = Keyword.get(options, :spawn_options, [])
    limit = Keyword.get(options, :max_output_bytes, 1_048_576)
    containment = Keyword.get(options, :containment, :group)
    remote = options[:remote]

    with true <- is_atom(codec) and codec not in [nil, false, true] and Code.ensure_loaded?(codec),
         true <- function_exported?(codec, :argv, 1) and function_exported?(codec, :decode, 2),
         true <-
           (is_nil(remote) and is_binary(executable) and Path.type(executable) == :absolute) or
             remote?(remote),
         true <- launch_arguments?(remote, arguments) and Keyword.keyword?(spawn_options),
         true <-
           Keyword.keys(spawn_options) --
             if(is_nil(remote),
               do: [:cwd, :env, :env_mode, :launcher, :bootstrap],
               else: [:bootstrap]
             ) == [],
         true <-
           length(Keyword.keys(spawn_options)) == length(Enum.uniq(Keyword.keys(spawn_options))),
         true <-
           containment in [:root, :group, :strong] and is_integer(limit) and limit in 1..1_048_576,
         true <-
           Keyword.get(options, :admission_mode, :contract_bound) in [
             :contract_bound,
             :constrained_service,
             :trusted_dynamic
           ],
         true <- is_function(options[:admission_policy], 3),
         true <-
           is_nil(options[:principal_resolver]) or is_function(options[:principal_resolver], 1) do
      {:ok,
       [
         context: %{
           id: plan.id,
           authority: plan.authority,
           epoch: identity(),
           executable: executable,
           argv: arguments,
           codec: codec,
           spawn_options: spawn_options,
           containment: containment,
           limit: limit,
           remote: remote,
           catalog: options[:catalog],
           policy: options[:admission_policy],
           principal_resolver: options[:principal_resolver],
           mode: Keyword.get(options, :admission_mode, :contract_bound)
         }
       ]}
    else
      _ -> {:error, Error.new(:invalid_cli_configuration)}
    end
  end

  def prepare(_, _), do: {:error, Error.new(:invalid_cli_configuration)}

  @impl true
  def invoke(
        %Target{node: :local, authority_id: authority, selector: {:backend, id}},
        %Request{} = request,
        context: %{authority: authority, id: id} = context
      ) do
    # Preflight cannot acquire a process. Exceptions here are positively before
    # effects; the acquisition boundary below is entered exactly once.
    case preflight(request, context, now()) do
      {:ok, prepared, arguments, deadline} ->
        execute(request, prepared, arguments, deadline, context)

      {:error, error} ->
        Outcome.rejected(request, error)
    end
  end

  def invoke(_, request, _), do: Outcome.rejected(request, :invalid_target)

  defp preflight(request, context, started) do
    with :ok <- Request.ingress(request),
         true <- is_nil(request.scope),
         {:ok, prepared} <- Authority.prepare(context.catalog, request, %{}, 0),
         true <- not Authority.contains_handle?(prepared.operation.payload),
         {:ok, principal} <- principal(context, self()),
         access = Admission.access(principal, prepared),
         fence = %{"authority_id" => context.authority, "authority_epoch" => context.epoch},
         {:ok, evidence, grant} <- context.policy.(request, fence, access),
         :ok <- Admission.check(request, fence, access, evidence, grant),
         {:ok, argv} <- context.codec.argv(prepared.operation),
         true <- arguments?(argv),
         true <- launch_arguments?(context.remote, context.argv ++ argv),
         deadline = started + request.budget_ms,
         selection = %{
           authority: fence,
           access: access,
           deadline: deadline,
           caller_alive: true,
           lane_reserved: true,
           resources_authorized: true,
           session_live: true,
           profile: context.mode
         },
         :ok <- Admission.final(request, selection, evidence, :ok, now()) do
      {:ok, prepared, context.argv ++ argv, deadline}
    else
      {:error, %Error{} = error} -> {:error, error}
      _ -> {:error, Error.new(:admission_denied)}
    end
  rescue
    _ -> {:error, Error.new(:invalid_cli_preflight)}
  catch
    _, _ -> {:error, Error.new(:invalid_cli_preflight)}
  end

  defp execute(request, prepared, arguments, deadline, context) do
    if now() >= deadline do
      Outcome.rejected(request, :deadline_exceeded)
    else
      options =
        Keyword.merge(context.spawn_options,
          deadline: deadline,
          max_input_bytes: 0,
          max_output_bytes: context.limit,
          containment: context.containment
        )

      result = acquire(context, arguments, options)

      receipt =
        case result do
          {:ok, %{result: %SubCore.Contract.Result{} = native, stdout: stdout}} ->
            if native.containment_requested == context.containment do
              decoded(request, native, stdout, context.codec)
            else
              Outcome.unknown(request, :containment_evidence_mismatch)
            end

          {:error, error} ->
            if Snakepit.Sub.Protocol.effect(error) == :not_applied,
              do: Outcome.rejected(request, :not_dispatched),
              else: Outcome.unknown(request, :command_evidence_unresolved)

          _ ->
            Outcome.unknown(request, :invalid_command_reply)
        end

      assessed = Authority.assess(request, prepared.definition, receipt)

      assessed =
        if match?(%Outcome{}, assessed) and receipt.resource_safety == :quarantine,
          do: %{assessed | resource_safety: :quarantine},
          else: assessed

      event =
        if match?(%Outcome{}, assessed),
          do: {:reply, assessed},
          else: {:fail, :invalid_command_reply}

      Authority.resolve(
        Authority.dispatch(request),
        event,
        %{worker_id: context.id, incarnation_id: context.epoch},
        now(),
        deadline
      )
    end
  end

  defp acquire(context, arguments, options) do
    case context.remote do
      nil -> Sub.run(context.executable, arguments, options)
      remote -> SubRemote.run(remote.client, remote.namespace, remote.profile, arguments, options)
    end
  rescue
    _ -> {:error, :cli_executor_failed}
  catch
    _, _ -> {:error, :cli_executor_lost}
  end

  defp decoded(request, native, stdout, codec) do
    case settle(native, stdout, codec) do
      {:ok, value} ->
        if Value.validate(value) == :ok and not Authority.contains_handle?(value),
          do: Outcome.completed(request, value),
          else: invalid_result(request)

      {:error, %Error{code: :incomplete_command_evidence} = error} ->
        %{Outcome.failed(request, error) | resource_safety: :quarantine}

      {:error, %Error{} = error} ->
        outcome = Outcome.failed(request, error)
        if Outcome.valid_for?(outcome, request), do: outcome, else: invalid_result(request)

      _ ->
        invalid_result(request)
    end
  rescue
    _ -> invalid_result(request)
  catch
    _, _ -> invalid_result(request)
  end

  defp invalid_result(request),
    do: %{
      Outcome.failed(request, Error.new(:invalid_foreign_result))
      | result_validity: :invalid,
        resource_safety: :quarantine
    }

  defp principal(%{principal_resolver: nil}, _), do: {:ok, Principal.local()}

  defp principal(context, caller) do
    case context.principal_resolver.(caller) do
      {:ok, principal} ->
        if Principal.valid?(principal),
          do: {:ok, principal},
          else: {:error, Error.new(:admission_denied)}

      _ ->
        {:error, Error.new(:admission_denied)}
    end
  end

  defp remote?(
         %{client: %SubAgent{} = client, namespace: <<_::128>> = namespace, profile: profile} =
           remote
       ),
       do:
         map_size(remote) == 3 and namespace != <<0::128>> and SubAgent.host?(client.host) and
           SubAgent.route?(client.route) and Contract.id?(profile) and
           Map.has_key?(client.route.profiles, profile)

  defp remote?(_), do: false
  defp launch_arguments?(nil, arguments), do: arguments?(arguments)

  defp launch_arguments?(remote, arguments),
    do:
      arguments?(arguments) and
        SubAgent.valid_launch?(remote.client, {:profile, remote.profile}, arguments)

  defp arguments?(arguments),
    do:
      is_list(arguments) and length(arguments) <= 4096 and
        Enum.all?(
          arguments,
          &(is_binary(&1) and String.valid?(&1) and not String.contains?(&1, <<0>>))
        ) and
        Enum.reduce(arguments, 0, &(byte_size(&1) + &2)) <= 245_504

  defp identity, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
  defp now, do: System.monotonic_time(:millisecond)

  # Cessation, output completeness and program-level success are distinct.
  def settle(
        %SubCore.Contract.Result{
          output_complete?: true,
          cleanup: {:confirmed, scope},
          containment_actual: scope,
          containment_requested: scope
        } = result,
        stdout,
        codec
      )
      when is_binary(stdout) and scope in [:root, :group, :strong] do
    case result.root_exit do
      {:code, code} when is_integer(code) and code >= 0 ->
        codec.decode(result, stdout)

      {:windows_code, code} when is_integer(code) and code in 0..4_294_967_295 ->
        codec.decode(result, stdout)

      {:signal, signal, _, core}
      when is_integer(signal) and signal > 0 and core in [true, false, :unknown] ->
        codec.decode(result, stdout)

      _ ->
        {:error, Error.new(:incomplete_command_evidence)}
    end
  end

  def settle(_, _, _), do: {:error, Error.new(:incomplete_command_evidence)}
end
