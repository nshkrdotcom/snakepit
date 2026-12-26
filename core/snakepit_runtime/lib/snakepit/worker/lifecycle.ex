defmodule Snakepit.Worker.Lifecycle.Provider do
  @moduledoc """
  OS authority boundary for an owned worker. No default implementation is assumed.

  `persist_intent/2` must durably record a recoverable containment identity before
  `launch/2`. Repeating it must retain an existing immutable intent and receipt,
  rejecting a conflicting specification rather than overwriting recovery state.
  `inspect/2` must inspect that identity, not a reusable PID. `:absent` is proof
  that the recorded containment no longer owns physical capacity, not a missing
  launch reply. A present receipt identifies the original contained workload,
  including descendants. Launch failure may follow an accepted OS launch;
  inspection of the original intent must recover that uncertainty.
  `reclaim/4` returns `:gone` only with evidence that this workload no longer owns
  physical capacity. Repeated inspection and reclamation must be idempotent.
  All callbacks must have a finite controller budget. A host task's termination
  does not cancel a previously accepted OS command or prove reclamation.

  The host calls `reconcile/1` once for each exclusive provider/store before any
  new children start. It must reclaim prior recorded workloads even if current
  configuration removed them. It returns an error if evidence or inventory
  bounds are insufficient. It must not remove recovery records silently.

  An adapter for bare Ports cannot promise descendant containment by implementing
  these callbacks with only an exit status. No provider is silently substituted.
  """
  alias Snakepit.Core.Error
  alias Snakepit.Worker.Observation
  @callback reconcile(term()) :: :ok | {:error, Error.t()}
  @callback persist_intent(map(), term()) :: :ok | {:error, Error.t()}
  @callback inspect(map(), term()) :: {:ok, :absent | {:present, term()}} | {:error, Error.t()}
  @callback launch(map(), term()) :: {:ok, term()} | {:error, Error.t()}
  @callback reclaim(map(), term(), term(), term()) :: {:ok, :gone} | {:error, Error.t()}
  @callback inventory(term()) :: {:ok, [map()]} | {:error, Error.t()}
  @callback retire_record(map(), term()) :: :ok | {:error, Error.t()}
  @optional_callbacks inventory: 1, retire_record: 2

  @doc "Optional deployment-owned authority predicate; not an atomic OS lock."
  def authority?(options) when is_list(options) do
    case Keyword.get(options, :authority_check) do
      # Deployment guarantees exclusivity for the full custody lifetime.
      nil -> true
      check when is_function(check, 0) -> check.() == true
      _ -> false
    end
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def authority?(_), do: true
end

defmodule Snakepit.Worker.Lifecycle do
  @moduledoc """
  Owned-workload custodian, supervised independently of a pool coordinator.

  Records intent before launch. After host death, a provider's durable record and
  containment identity allow a new custodian to inspect the original workload.
  This implementation reclaims recovered workloads before launching again; it
  does not reconstruct execution state or revive scopes. Missing proof retains
  capacity and prevents a replacement launch.

  A failed recovery or an uncertain launch keeps this custodian alive. It makes
  one asynchronous cleanup attempt using the original intent, then remains
  quarantined until an explicit `retire/2` retries cleanup. Endpoint startup
  failure has the same custody rule. Cleanup never launches a replacement.

  Orderly shutdown attempts reclamation within `shutdown_timeout_ms` (10 seconds
  by default). Abrupt death, timeout or failed proof leaves the durable record
  for the next reconciliation barrier; stopping a BEAM process is not proof.
  """
  use GenServer
  alias Snakepit.Core.Error
  alias Snakepit.Worker.Lifecycle.Provider
  alias Snakepit.Worker.Observation

  def start_link(opts),
    do:
      GenServer.start_link(
        __MODULE__,
        opts,
        Keyword.take(opts, [:name])
        |> Keyword.put(:timeout, Keyword.get(opts, :start_timeout, 60_000))
      )

  def child_spec(opts),
    do: %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      shutdown: Keyword.get(opts, :shutdown_timeout_ms, 10_000) + 1_000,
      restart: :permanent,
      type: :worker
    }

  defdelegate launch_proof(server), to: Snakepit.Worker.Custodian
  defdelegate attach(server, endpoint, identity), to: Snakepit.Worker.Custodian
  defdelegate retire(server, reason), to: Snakepit.Worker.Custodian
  def authority_lost(server), do: GenServer.call(server, :authority_lost)
  def status(server), do: GenServer.call(server, :status)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    provider = Keyword.fetch!(opts, :provider)
    options = Keyword.get(opts, :provider_options, [])
    intent = Keyword.fetch!(opts, :intent)
    shutdown_timeout = Keyword.get(opts, :shutdown_timeout_ms, 10_000)

    with true <- is_integer(shutdown_timeout) and shutdown_timeout in 1..60_000,
         {:ok, tasks} <- Task.Supervisor.start_link(),
         :ok <- provider_call(provider, :persist_intent, [intent, options]) do
      manager =
        case Keyword.get(opts, :manager) do
          pid when is_pid(pid) -> Process.monitor(pid)
          _ -> nil
        end

      state = %{
        provider: provider,
        options: options,
        intent: intent,
        receipt: :unknown,
        launch_secret: nil,
        tasks: tasks,
        task: nil,
        endpoint: nil,
        endpoint_monitor: nil,
        identity: nil,
        manager_monitor: manager,
        phase: :quarantined,
        capacity_owned: true,
        authority_valid: true,
        telemetry_sink: Keyword.get(opts, :telemetry_sink),
        reason: nil,
        last_error: nil,
        shutdown_timeout_ms: shutdown_timeout
      }

      case provision(state) do
        {:ok, running} ->
          {:ok, running}

        {:error, error, uncertain} ->
          # Intent is durable, so an error must not discard the only live
          # custodian. In particular, a failed launch reply may hide acceptance.
          retained = %{
            uncertain
            | phase: :quarantined,
              capacity_owned: true,
              reason: {:startup_failed, error},
              last_error: error
          }

          {:ok, retained, {:continue, :reclaim_startup}}
      end
    else
      false -> {:stop, Error.new(:invalid_shutdown_budget)}
      {:error, %Error{} = error} -> {:stop, error}
      _ -> {:stop, Error.new(:intent_not_established)}
    end
  end

  defp provision(state) do
    case recover(state) do
      {:ok, recovered} ->
        secret = :crypto.strong_rand_bytes(32)
        launch_options = Keyword.put(state.options, :launch_secret, secret)

        case provider_call(state.provider, :launch, [state.intent, launch_options]) do
          {:ok, receipt} ->
            {:ok,
             %{
               recovered
               | phase: :running,
                 receipt: {:known, receipt},
                 capacity_owned: true,
                 launch_secret: secret
             }}

          result ->
            {:error, failure(result, :invalid_launch_receipt),
             %{recovered | receipt: :unknown, capacity_owned: true}}
        end

      {:error, _, _} = error ->
        error
    end
  end

  defp recover(state) do
    case provider_call(state.provider, :inspect, [state.intent, state.options]) do
      {:ok, :absent} ->
        {:ok, %{state | receipt: :unknown, capacity_owned: false}}

      {:ok, {:present, receipt}} ->
        recovered = %{state | receipt: {:known, receipt}}

        case provider_call(state.provider, :reclaim, [
               state.intent,
               receipt,
               :host_authority_restarted,
               state.options
             ]) do
          {:ok, :gone} -> {:ok, %{recovered | receipt: :unknown, capacity_owned: false}}
          result -> {:error, failure(result, :invalid_reclamation_evidence), recovered}
        end

      result ->
        {:error, failure(result, :invalid_inspection_evidence), state}
    end
  end

  @impl true
  def handle_continue(:reclaim_startup, state), do: {:noreply, reclaim(state, state.reason)}

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     Map.take(state, [:phase, :capacity_owned, :identity, :last_error, :reason, :authority_valid]),
     state}
  end

  def handle_call(
        :launch_proof,
        _from,
        %{phase: :running, authority_valid: true, endpoint: nil} = state
      ) do
    if Provider.authority?(state.options) and is_binary(state.launch_secret),
      do: {:reply, {:ok, state.launch_secret}, state},
      else: {:reply, {:error, Error.new(:launch_proof_unavailable)}, state}
  end

  def handle_call(:launch_proof, _from, state),
    do: {:reply, {:error, Error.new(:launch_proof_unavailable)}, state}

  def handle_call(:authority_lost, _from, state) do
    if state.endpoint, do: send(state.endpoint, {:snakepit_custody_lost, self()})
    # A previously accepted OS command cannot be cancelled by killing its controller.
    if state.task, do: Task.shutdown(state.task, :brutal_kill)

    {:reply, :ok,
     %{
       state
       | authority_valid: false,
         phase: :quarantined,
         task: nil,
         last_error: Error.new(:store_authority_lost)
     }}
  end

  def handle_call(
        {:attach, endpoint, identity},
        {endpoint, _},
        %{phase: :running, authority_valid: true, endpoint: nil, receipt: {:known, receipt}} =
          state
      ) do
    with true <-
           Map.get(identity, :launch_verified) == true and Provider.authority?(state.options),
         {:ok, {:present, ^receipt}} <-
           provider_call(state.provider, :inspect, [state.intent, state.options]) do
      {:reply, :ok,
       %{
         state
         | endpoint: endpoint,
           endpoint_monitor: Process.monitor(endpoint),
           identity: Map.delete(identity, :launch_verified),
           launch_secret: nil
       }}
    else
      _ -> {:reply, {:error, Error.new(:owned_peer_unverified)}, state}
    end
  end

  def handle_call({:attach, _, _}, _from, state),
    do: {:reply, {:error, Error.new(:not_running)}, state}

  def handle_call({:retire, reason}, {caller, _}, state) do
    if is_nil(state.endpoint) or caller == state.endpoint or state.phase == :quarantined or
         not Process.alive?(state.endpoint) do
      {:reply, :ok, reclaim(state, reason)}
    else
      {:reply, {:error, Error.new(:endpoint_drain_required)}, state}
    end
  end

  @impl true
  def handle_info({ref, {:reclamation, receipt, result}}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | receipt: receipt, task: nil}

    case result do
      {:ok, :gone} ->
        {:noreply,
         %{state | phase: :gone, capacity_owned: false, launch_secret: nil, last_error: nil}}

      _ ->
        {:noreply,
         %{
           state
           | phase: :quarantined,
             last_error: failure(result, :invalid_reclamation_evidence)
         }}
    end
  end

  def handle_info({ref, _}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])

    {:noreply,
     %{
       state
       | phase: :quarantined,
         task: nil,
         last_error: Error.new(:invalid_reclamation_evidence)
     }}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: %{ref: ref}} = state),
    do:
      {:noreply,
       %{state | phase: :quarantined, task: nil, last_error: Error.new(:reclamation_task_down)}}

  def handle_info({:DOWN, ref, :process, _, reason}, %{endpoint_monitor: ref} = state),
    do: {:noreply, reclaim(state, {:endpoint_down, reason})}

  def handle_info({:DOWN, ref, :process, _, reason}, %{manager_monitor: ref} = state),
    do: {:noreply, reclaim(state, {:manager_down, reason})}

  def handle_info({:EXIT, tasks, reason}, %{tasks: tasks} = state),
    do: {:stop, {:task_supervisor_down, reason}, state}

  def handle_info(_, state), do: {:noreply, state}

  defp reclaim(%{authority_valid: false} = state, _), do: state
  defp reclaim(%{phase: :gone} = state, _), do: state
  defp reclaim(%{task: task} = state, _) when not is_nil(task), do: state

  defp reclaim(state, reason) do
    if Provider.authority?(state.options) do
      if state.endpoint, do: send(state.endpoint, {:snakepit_custody_lost, self()})
      task = cleanup_task(state, reason)
      Observation.emit(state.telemetry_sink, [:snakepit, :lifecycle, :reclaiming], %{}, %{})
      %{state | task: task, phase: :reclaiming, reason: reason, last_error: nil}
    else
      if state.endpoint, do: send(state.endpoint, {:snakepit_custody_lost, self()})

      %{
        state
        | authority_valid: false,
          phase: :quarantined,
          last_error: Error.new(:store_authority_lost)
      }
    end
  end

  defp cleanup_task(state, reason) do
    Task.Supervisor.async_nolink(state.tasks, fn ->
      case cleanup(state.provider, state.intent, state.receipt, reason, state.options) do
        {:reclamation, receipt, {:ok, :gone}} = result ->
          retire_record(state, result, receipt)

        result ->
          result
      end
    end)
  end

  defp retire_record(state, result, receipt) do
    if function_exported?(state.provider, :retire_record, 2) do
      case provider_call(state.provider, :retire_record, [state.intent, state.options]) do
        :ok -> result
        error -> {:reclamation, receipt, error}
      end
    else
      result
    end
  end

  defp cleanup(provider, intent, {:known, receipt} = known, reason, options) do
    {:reclamation, known, provider_call(provider, :reclaim, [intent, receipt, reason, options])}
  end

  defp cleanup(provider, intent, :unknown, reason, options) do
    case provider_call(provider, :inspect, [intent, options]) do
      {:ok, :absent} -> {:reclamation, :unknown, {:ok, :gone}}
      {:ok, {:present, receipt}} -> cleanup(provider, intent, {:known, receipt}, reason, options)
      result -> {:reclamation, :unknown, {:error, failure(result, :invalid_inspection_evidence)}}
    end
  end

  defp provider_call(provider, callback, arguments) do
    if callback in [:persist_intent, :launch, :reclaim, :retire_record] and
         not Provider.authority?(List.last(arguments)),
       do: {:error, Error.new(:store_authority_lost)},
       else: apply(provider, callback, arguments)
  rescue
    _ ->
      {:error,
       Error.new(:provider_callback_failed, "", %{"callback" => Atom.to_string(callback)})}
  catch
    _, _ ->
      {:error,
       Error.new(:provider_callback_failed, "", %{"callback" => Atom.to_string(callback)})}
  end

  defp failure({:error, %Error{} = error}, _code), do: error
  defp failure(_result, code), do: Error.new(code)

  @impl true
  def format_status(status), do: Map.put(status, :state, :redacted_lifecycle)

  @impl true
  def terminate(reason, state) do
    # A finite best-effort window runs while the owned pair still has custody.
    # Timeout kills only the controller task; the immutable provider record
    # remains the recovery obligation and never becomes synthetic :gone proof.
    try do
      if state.capacity_owned and state.authority_valid and Provider.authority?(state.options) do
        task = state.task || cleanup_task(state, {:host_shutdown, reason})
        Task.yield(task, state.shutdown_timeout_ms) || Task.shutdown(task, :brutal_kill)
      end
    catch
      _, _ -> :ok
    after
      Process.exit(state.tasks, :shutdown)
    end

    :ok
  end
end
