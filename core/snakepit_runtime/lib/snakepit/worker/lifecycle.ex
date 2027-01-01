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
  One owned-workload custodian with one prepared provider-effect lane.

  Startup, inspection, proof, attachment and reclamation run outside this
  control owner. The stable host retains the lane through controller restarts.
  Exact worker DOWN and revalidation of the original state release local work;
  native capacity needs sufficient original-scope cessation. A late startup
  result cannot revive the original readiness end or start another launch.
  """
  use GenServer
  alias Snakepit.Core.Error
  alias Snakepit.Worker.Lifecycle.{Effects, Provider}
  alias Snakepit.Worker.Observation
  defp now, do: System.monotonic_time(:millisecond)

  @doc false
  def prepare(opts) do
    opts
    |> Keyword.put_new_lazy(:effect_owner, fn -> Effects.new(self()) end)
    |> Keyword.update(:telemetry_sink, nil, &Observation.prepare/1)
  end

  def start_link(opts) do
    budget = Keyword.get(opts, :start_timeout, 60_000)

    if is_integer(budget) and budget in 1..3_600_000 do
      deadline = min(now() + budget, Keyword.get(opts, :original_end, now() + budget))
      opts = prepare(opts)

      case GenServer.start_link(__MODULE__, {opts, deadline}, Keyword.take(opts, [:name])) do
        {:ok, pid} = started ->
          try do
            GenServer.call(pid, {:ready, deadline}, max(1, deadline - now()) + 100)
          catch
            :exit, _ -> :unready
          end

          if Process.alive?(pid), do: started, else: {:error, Error.new(:startup_owner_down)}

        other ->
          other
      end
    else
      {:error, Error.new(:invalid_startup_budget)}
    end
  end

  def child_spec(opts) do
    opts = prepare(opts)

    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      shutdown: Keyword.get(opts, :shutdown_timeout_ms, 10_000) + 1_000,
      restart: :permanent,
      type: :worker
    }
  end

  defdelegate launch_proof(server), to: Snakepit.Worker.Custodian
  defdelegate attach(server, endpoint, identity), to: Snakepit.Worker.Custodian
  defdelegate retire(server, reason), to: Snakepit.Worker.Custodian
  def authority_lost(server), do: GenServer.call(server, :authority_lost)
  def status(server), do: GenServer.call(server, :status)

  @impl true
  def init({opts, deadline}) do
    Process.flag(:trap_exit, true)
    shutdown = Keyword.get(opts, :shutdown_timeout_ms, 10_000)

    if is_integer(shutdown) and shutdown in 1..60_000 do
      permit = :atomics.new(2, signed: false)
      :atomics.put(permit, 1, 1)
      :atomics.put(permit, 2, 1)

      state = %{
        provider: Keyword.fetch!(opts, :provider),
        options: Keyword.get(opts, :provider_options, []),
        intent: Keyword.fetch!(opts, :intent),
        receipt: :unknown,
        launch_secret: nil,
        effect_owner: Keyword.fetch!(opts, :effect_owner),
        controller: self(),
        permit: permit,
        task: nil,
        runtime_authority: Keyword.get(opts, :runtime_authority),
        endpoint: nil,
        endpoint_monitor: nil,
        identity: nil,
        manager_monitor:
          if(is_pid(opts[:manager]), do: Process.monitor(opts[:manager]), else: nil),
        phase: :starting,
        capacity_owned: true,
        authority_valid: true,
        telemetry_sink: opts[:telemetry_sink],
        reason: nil,
        pending_retire: nil,
        last_error: nil,
        shutdown_timeout_ms: shutdown,
        startup: %{deadline: deadline, waiter: nil, result: nil, expired: false}
      }

      {:ok, start_effect(state, :startup, deadline, nil, fn -> provision(state, deadline) end)}
    else
      {:stop, Error.new(:invalid_shutdown_budget)}
    end
  end

  defp start_effect(state, kind, deadline, from, work) do
    token = make_ref()

    case Effects.submit(state.effect_owner, self(), token, work) do
      :ok ->
        timer = Process.send_after(self(), {:effect_deadline, token}, max(0, deadline - now()))

        %{
          state
          | task: %{
              token: token,
              worker: nil,
              kind: kind,
              deadline: deadline,
              from: from,
              timer: timer,
              expired: false
            }
        }

      _ ->
        if from, do: GenServer.reply(from, {:error, Error.new(:effect_pending)})

        state = %{
          state
          | phase: :quarantined,
            capacity_owned: true,
            last_error: Error.new(:effect_pending)
        }

        if kind == :startup, do: startup_result(state, {:error, state.last_error}), else: state
    end
  end

  defp startup_result(state, result) do
    original = state.startup.result || result
    if state.startup.waiter, do: GenServer.reply(state.startup.waiter, original)
    %{state | startup: %{state.startup | result: original, waiter: nil}}
  end

  @impl true
  def handle_call({:ready, deadline}, from, %{startup: %{deadline: deadline} = startup} = state) do
    cond do
      startup.result != nil -> {:reply, startup.result, state}
      startup.waiter != nil -> {:reply, {:error, Error.new(:startup_pending)}, state}
      true -> {:noreply, %{state | startup: %{startup | waiter: from}}}
    end
  end

  def handle_call({:ready, _}, _, state),
    do: {:reply, {:error, Error.new(:invalid_request)}, state}

  def handle_call(:status, _, state) do
    pending =
      if state.task, do: Map.take(state.task, [:kind, :deadline, :expired, :worker]), else: nil

    {:reply,
     Map.take(state, [:phase, :capacity_owned, :identity, :last_error, :reason, :authority_valid])
     |> Map.put(:pending_effect, pending)
     |> Map.put(:effect_capacity, 1)
     |> Map.put(:effect_charged, Effects.pending?(state.effect_owner))
     |> Map.put(:diagnostics, Observation.snapshot(state.telemetry_sink))
     |> Map.put(:startup, Map.take(state.startup, [:deadline, :expired, :result])), state}
  end

  def handle_call(
        :launch_proof,
        from,
        %{phase: :running, authority_valid: true, endpoint: nil, task: nil} = state
      ) do
    deadline = now() + 5000

    {:noreply,
     start_effect(state, :proof, deadline, from, fn -> permitted?(state, :proof, deadline) end)}
  end

  def handle_call(:launch_proof, _, state),
    do: {:reply, {:error, Error.new(:launch_proof_unavailable)}, state}

  def handle_call(:authority_lost, _, state) do
    :atomics.put(state.permit, 1, 0)
    :atomics.put(state.permit, 2, 0)
    if state.endpoint, do: send(state.endpoint, {:snakepit_custody_lost, self()})

    {:reply, :ok,
     %{
       state
       | authority_valid: false,
         phase: :quarantined,
         launch_secret: nil,
         last_error: Error.new(:store_authority_lost)
     }}
  end

  def handle_call({:attach, endpoint, identity}, from, state),
    do: handle_call({:attach, endpoint, identity, now() + 5000}, from, state)

  def handle_call(
        {:attach, endpoint, identity, deadline},
        {endpoint, _} = from,
        %{
          phase: :running,
          authority_valid: true,
          endpoint: nil,
          task: nil,
          receipt: {:known, receipt}
        } = state
      )
      when is_integer(deadline) do
    if Map.get(identity, :launch_verified) == true and now() < deadline do
      deadline = min(deadline, now() + 5000)

      work = fn ->
        case provider_call(state, :inspect, [state.intent, state.options], :attach, deadline) do
          {:ok, {:present, ^receipt}} ->
            {:attached, endpoint, Map.delete(identity, :launch_verified)}

          other ->
            {:error, failure(other, :owned_peer_unverified)}
        end
      end

      {:noreply, start_effect(state, :attach, deadline, from, work)}
    else
      {:reply, {:error, Error.new(:owned_peer_unverified)}, state}
    end
  end

  def handle_call({:attach, _, _, _}, _, state),
    do: {:reply, {:error, Error.new(:not_running)}, state}

  def handle_call({:retire, reason}, {caller, _}, state) do
    if is_nil(state.endpoint) or caller == state.endpoint or state.phase == :quarantined or
         not Process.alive?(state.endpoint) do
      :atomics.put(state.permit, 2, 0)
      {:reply, :ok, reclaim(%{state | pending_retire: state.pending_retire || reason}, reason)}
    else
      {:reply, {:error, Error.new(:endpoint_drain_required)}, state}
    end
  end

  @impl true
  def handle_info(
        {:lifecycle_effect_started, token, worker},
        %{task: %{token: token} = task} = state
      ),
      do: {:noreply, %{state | task: %{task | worker: worker}}}

  def handle_info({:effect_deadline, token}, %{task: %{token: token} = task} = state) do
    error = Error.new(:provider_deadline_exceeded)
    if task.from, do: GenServer.reply(task.from, {:error, error})

    next = %{
      state
      | phase: :quarantined,
        task: %{task | from: nil, expired: true},
        last_error: error
    }

    next =
      if task.kind == :startup do
        :atomics.put(state.permit, 2, 0)
        startup_result(%{next | startup: %{next.startup | expired: true}}, {:error, error})
      else
        next
      end

    {:noreply, next}
  end

  def handle_info(
        {:lifecycle_effect_complete, token, worker, reason, result},
        %{task: %{token: token} = task} = state
      ) do
    true = task.worker == worker
    Process.cancel_timer(task.timer)

    timely =
      reason == :normal and not task.expired and now() < task.deadline and state.authority_valid

    next = settle_effect(%{state | task: nil}, task, result, timely)

    {:noreply,
     if(next.pending_retire && next.task == nil,
       do: reclaim(next, next.pending_retire),
       else: next
     )}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{endpoint_monitor: ref} = state),
    do:
      {:noreply,
       reclaim(%{state | pending_retire: {:endpoint_down, reason}}, {:endpoint_down, reason})}

  def handle_info({:DOWN, ref, :process, _, reason}, %{manager_monitor: ref} = state),
    do:
      {:noreply,
       reclaim(%{state | pending_retire: {:manager_down, reason}}, {:manager_down, reason})}

  def handle_info(_, state), do: {:noreply, state}

  defp settle_effect(state, %{kind: :startup}, {:startup, {:ok, receipt, secret}}, true)
       when is_nil(state.pending_retire) do
    state
    |> Map.merge(%{
      phase: :running,
      receipt: {:known, receipt},
      launch_secret: secret,
      capacity_owned: true,
      last_error: nil
    })
    |> startup_result(:ok)
  end

  defp settle_effect(state, %{kind: :startup}, result, _) do
    receipt =
      case result do
        {:startup, {:ok, receipt, _}} -> {:known, receipt}
        {:startup, {:error, _, receipt}} -> receipt
        _ -> state.receipt
      end

    error =
      case result do
        {:startup, {:error, %Error{} = error, _}} -> error
        _ -> Error.new(:startup_unresolved)
      end

    state = %{
      state
      | phase: :quarantined,
        receipt: receipt,
        launch_secret: nil,
        capacity_owned: true,
        last_error: error,
        pending_retire: state.pending_retire || {:startup_failed, error}
    }

    startup_result(state, {:error, error})
  end

  defp settle_effect(state, %{kind: :proof} = task, result, timely) do
    answer =
      if timely and result == true and state.phase == :running and is_nil(state.endpoint) and
           is_nil(state.pending_retire) and
           is_binary(state.launch_secret),
         do: {:ok, state.launch_secret},
         else: {:error, Error.new(:launch_proof_unavailable)}

    if task.from, do: GenServer.reply(task.from, answer)
    state
  end

  defp settle_effect(state, %{kind: :attach} = task, {:attached, endpoint, identity}, true) do
    if state.phase == :running and is_nil(state.pending_retire) and Process.alive?(endpoint) do
      if task.from, do: GenServer.reply(task.from, :ok)

      %{
        state
        | endpoint: endpoint,
          endpoint_monitor: Process.monitor(endpoint),
          identity: identity,
          launch_secret: nil
      }
    else
      if task.from, do: GenServer.reply(task.from, {:error, Error.new(:owned_peer_unverified)})
      state
    end
  end

  defp settle_effect(state, %{kind: :attach} = task, _, _) do
    if task.from, do: GenServer.reply(task.from, {:error, Error.new(:owned_peer_unverified)})
    state
  end

  defp settle_effect(state, %{kind: :cleanup}, {:reclamation, receipt, {:ok, :gone}}, true),
    do: %{
      state
      | phase: :gone,
        capacity_owned: false,
        launch_secret: nil,
        receipt: receipt,
        pending_retire: nil,
        last_error: nil
    }

  defp settle_effect(state, %{kind: :cleanup}, result, _) do
    receipt =
      case result do
        {:reclamation, receipt, _} -> receipt
        _ -> state.receipt
      end

    error =
      case result do
        {:reclamation, _, result} -> failure(result, :invalid_reclamation_evidence)
        _ -> Error.new(:reclamation_task_down)
      end

    %{
      state
      | phase: :quarantined,
        capacity_owned: true,
        receipt: receipt,
        pending_retire: nil,
        last_error: error
    }
  end

  defp reclaim(%{authority_valid: false} = state, _), do: state
  defp reclaim(%{phase: :gone} = state, _), do: %{state | pending_retire: nil}
  defp reclaim(%{task: task} = state, _) when not is_nil(task), do: state

  defp reclaim(state, reason) do
    if state.endpoint, do: send(state.endpoint, {:snakepit_custody_lost, self()})
    deadline = now() + state.shutdown_timeout_ms
    Observation.emit(state.telemetry_sink, [:snakepit, :lifecycle, :reclaiming], %{}, %{})

    start_effect(
      %{state | phase: :reclaiming, pending_retire: nil, reason: reason},
      :cleanup,
      deadline,
      nil,
      fn -> cleanup(state, reason, deadline) end
    )
  end

  defp provision(state, deadline) do
    result =
      with :ok <-
             provider_call(
               state,
               :persist_intent,
               [state.intent, state.options],
               :startup,
               deadline
             ),
           {:ok, recovered} <- recover(state, deadline),
           true <- permitted?(state, :startup, deadline) do
        secret = :crypto.strong_rand_bytes(32)
        options = Keyword.put(state.options, :launch_secret, secret)

        case provider_call(state, :launch, [state.intent, options], :startup, deadline) do
          {:ok, receipt} -> {:ok, receipt, secret}
          other -> {:error, failure(other, :invalid_launch_receipt), recovered}
        end
      else
        {:error, %Error{} = error, receipt} -> {:error, error, receipt}
        {:error, %Error{} = error} -> {:error, error, :unknown}
        _ -> {:error, Error.new(:startup_expired), :unknown}
      end

    {:startup, result}
  end

  defp recover(state, deadline) do
    case provider_call(state, :inspect, [state.intent, state.options], :startup, deadline) do
      {:ok, :absent} ->
        {:ok, :unknown}

      {:ok, {:present, receipt}} ->
        case provider_call(
               state,
               :reclaim,
               [state.intent, receipt, :host_authority_restarted, state.options],
               :startup,
               deadline
             ) do
          {:ok, :gone} -> {:ok, :unknown}
          result -> {:error, failure(result, :invalid_reclamation_evidence), {:known, receipt}}
        end

      result ->
        {:error, failure(result, :invalid_inspection_evidence), :unknown}
    end
  end

  defp cleanup(state, reason, deadline) do
    receipt =
      case state.receipt do
        {:known, _} = known ->
          {:ok, known}

        :unknown ->
          case provider_call(state, :inspect, [state.intent, state.options], :cleanup, deadline) do
            {:ok, :absent} -> {:ok, :absent}
            {:ok, {:present, receipt}} -> {:ok, {:known, receipt}}
            other -> {:error, failure(other, :invalid_inspection_evidence)}
          end
      end

    result =
      case receipt do
        {:ok, :absent} ->
          {:reclamation, :unknown, {:ok, :gone}}

        {:ok, {:known, value} = known} ->
          {:reclamation, known,
           provider_call(
             state,
             :reclaim,
             [state.intent, value, reason, state.options],
             :cleanup,
             deadline
           )}

        {:error, error} ->
          {:reclamation, state.receipt, {:error, error}}
      end

    case result do
      {:reclamation, receipt, {:ok, :gone}} ->
        if function_exported?(state.provider, :retire_record, 2) do
          case provider_call(
                 state,
                 :retire_record,
                 [state.intent, state.options],
                 :cleanup,
                 deadline
               ) do
            :ok -> result
            error -> {:reclamation, receipt, error}
          end
        else
          result
        end

      _ ->
        result
    end
  end

  defp permitted?(state, kind, deadline) do
    before =
      now() < deadline and runtime_authority?(state) and :atomics.get(state.permit, 1) == 1 and
        (kind == :cleanup or
           (:atomics.get(state.permit, 2) == 1 and Process.alive?(state.controller)))

    before and Provider.authority?(state.options) and now() < deadline and
      runtime_authority?(state) and
      :atomics.get(state.permit, 1) == 1 and
      (kind == :cleanup or
         (:atomics.get(state.permit, 2) == 1 and Process.alive?(state.controller)))
  end

  defp runtime_authority?(%{runtime_authority: nil}), do: true
  defp runtime_authority?(%{runtime_authority: root}) when is_pid(root), do: Process.alive?(root)
  defp runtime_authority?(_), do: false

  defp provider_call(state, callback, arguments, kind, deadline) do
    if permitted?(state, kind, deadline),
      do: apply(state.provider, callback, arguments),
      else: {:error, Error.new(:provider_admission_closed)}
  rescue
    _ ->
      {:error,
       Error.new(:provider_callback_failed, "", %{"callback" => Atom.to_string(callback)})}
  catch
    _, _ ->
      {:error,
       Error.new(:provider_callback_failed, "", %{"callback" => Atom.to_string(callback)})}
  end

  defp failure({:error, %Error{} = error}, _), do: error
  defp failure(_, code), do: Error.new(code)

  @impl true
  def format_status(status), do: Map.put(status, :state, :redacted_lifecycle)

  @impl true
  def terminate(reason, state) do
    :atomics.put(state.permit, 2, 0)

    if state.capacity_owned and state.authority_valid do
      deadline = now() + state.shutdown_timeout_ms

      retiring =
        if state.task,
          do: state,
          else:
            start_effect(state, :cleanup, deadline, nil, fn ->
              cleanup(state, {:host_shutdown, reason}, deadline)
            end)

      if retiring.task do
        token = retiring.task.token

        receive do
          {:lifecycle_effect_complete, ^token, _, _, _} -> :ok
        after
          max(0, deadline - now()) -> :ok
        end
      end
    end

    # The prepared effect owner survives this controller and retains a live
    # callback. Timeout never kills it, frees its gate or manufactures :gone.
    :ok
  end
end
