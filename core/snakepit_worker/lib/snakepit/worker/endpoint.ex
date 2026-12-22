defmodule Snakepit.Worker.Endpoint do
  @moduledoc """
  Independently startable, serial execution authority for one guest incarnation.

  This serial reference models bounded pure policy snapshots only. Dynamic
  lookups use Admission.Policy outside the serialized session control loop.
  A direct call starts no pool and has no hidden admission queue. Caller identity
  is local metadata; pools preserve `:caller` when forwarding through a task.
  Unknown results quarantine the endpoint. Killing a task is not evidence that
  guest execution stopped. OS reclamation belongs to a separate Custodian.
  """
  use GenServer
  @behaviour Snakepit.Core.Service
  alias Snakepit.Worker.Observation

  alias Snakepit.Core.{
    Admission,
    Attempt,
    Catalog,
    Principal,
    Contract,
    Error,
    Handle,
    Operation,
    Outcome,
    Publication,
    Request,
    Requirements,
    Eligibility,
    Scope,
    Settlement,
    Trace,
    Value
  }

  alias Snakepit.Worker.Custodian

  # Private, single-turn evidence of the endpoint decision. This type is
  # neither a transferable credential nor a substitute for Admission.check/5.
  defmodule Admitted do
    @moduledoc false
    @enforce_keys [:request, :action, :fence, :deadline, :prepared, :principal]
    defstruct @enforce_keys
  end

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
      id: {__MODULE__, Keyword.fetch!(opts, :id)},
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent,
      type: :worker
    }

  @impl Snakepit.Core.Service
  def invoke(server, %Request{} = request, opts \\ []) do
    call(server, {:invoke, request, caller(opts), now()}, request)
  end

  @impl Snakepit.Core.Service
  def open_scope(server, owner_id, opts \\ []) do
    request = resource_request("open_scope", nil, %{}, opts)

    opts =
      opts
      |> Keyword.put(:request_id, request.request_id)
      |> Keyword.put(:attempt_id, request.attempt_id)
      |> Keyword.put(:trace, request.trace)

    try do
      GenServer.call(server, {:open_scope, owner_id, caller(opts), opts, now()}, :infinity)
      |> receive_publication()
    catch
      :exit, _ ->
        {:error,
         Error.new(:scope_open_unknown, "Scope creation may have completed", %{
           "request_id" => request.request_id,
           "attempt_id" => request.attempt_id,
           "trace_id" => request.trace.trace_id
         })}
    end
  end

  @impl Snakepit.Core.Service
  def close_scope(server, %Scope{} = scope, opts \\ []) do
    request = resource_request("close_scope", scope, %{"scope" => Scope.to_map(scope)}, opts)
    call(server, {:resource, :close_scope, request, caller(opts), now()}, request)
  end

  @impl Snakepit.Core.Service
  def release(server, %Scope{} = scope, handles, opts \\ []) do
    request =
      resource_request(
        "release",
        scope,
        %{"scope" => Scope.to_map(scope), "handles" => Enum.map(handles, &Handle.to_map/1)},
        opts
      )

    if Enum.all?(handles, &Handle.valid_for?(&1, scope)),
      do: call(server, {:resource, :release, request, caller(opts), now()}, request),
      else: Outcome.rejected(request, :stale_handle)
  end

  @impl Snakepit.Core.Service
  def describe(server), do: GenServer.call(server, :describe)
  @impl Snakepit.Core.Service
  def subscribe(server, subscriber), do: GenServer.call(server, {:subscribe, subscriber})
  @impl Snakepit.Core.Service
  def unsubscribe(server, token), do: GenServer.call(server, {:unsubscribe, token})
  def drain(server, opts \\ []), do: GenServer.call(server, {:drain, opts})

  def status(server), do: GenServer.call(server, :status)
  def reconnect(server), do: GenServer.call(server, :reconnect, :infinity)

  defp call(server, message, request) do
    GenServer.call(server, message, :infinity) |> receive_publication()
  catch
    :exit, _ -> Outcome.unknown(request, :authority_down)
  end

  defp receive_publication(%Publication{owner: owner, result: result, confirm: confirm})
       when owner == self(),
       do: confirm.(result)

  defp receive_publication(result), do: result

  defp caller(opts), do: Keyword.get(opts, :caller, self())
  defp now, do: System.monotonic_time(:millisecond)
  defp id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  defp installed?(%Catalog{entries: entries}) when is_map(entries) and map_size(entries) in 1..4096 do
    Enum.all?(entries, fn {ref, definition} ->
      adapter = definition.adapter
      definition.ref == ref and Code.ensure_loaded?(adapter) and
        function_exported?(adapter, :lower, 3) and function_exported?(adapter, :validate_result, 2)
    end)
  end
  defp installed?(_), do: false

  @doc "Resolve the endpoint's immutable startup controls before external effects."
  def validate_options(opts) do
    keys = [
      :id,
      :authority_id,
      :authority_epoch,
      :binding,
      :binding_options,
      :ownership,
      :name,
      :max_scopes,
      :max_budget_ms,
      :start_timeout,
      :warmup,
      :catalog,
      :principal_resolver,
      :admission_policy,
      :admission_mode,
      :labels,
      :profile,
      :resource_facts,
      :telemetry_sink,
      :task_supervisor
    ]

    if Keyword.keyword?(opts) and Enum.uniq(Keyword.keys(opts)) == Keyword.keys(opts) and
         Enum.all?(Keyword.keys(opts), &(&1 in keys)) and
         Contract.id?(opts[:authority_id]) and Contract.id?(opts[:id]) and
         (not Keyword.has_key?(opts, :authority_epoch) or Contract.id?(opts[:authority_epoch])) and
         is_atom(opts[:binding]) and opts[:binding] not in [nil, false, true] and
         Keyword.has_key?(opts, :binding_options) and not is_nil(opts[:binding_options]) and
         valid_limit?(Keyword.get(opts, :max_scopes, 1_024), 1, 1_048_576) and
         valid_limit?(
           Keyword.get(opts, :max_budget_ms, Request.maximum_budget_ms()),
           1,
           Request.maximum_budget_ms()
         ) and
         valid_limit?(Keyword.get(opts, :start_timeout, 60_000), 1, 3_600_000) and
         ((Keyword.get(opts, :admission_mode, :contract_bound) == :contract_bound and
             installed?(opts[:catalog])) or
           (opts[:admission_mode] in [:trusted_dynamic, :named_service] and is_nil(opts[:catalog]))) and
         (is_nil(opts[:principal_resolver]) or is_function(opts[:principal_resolver], 1)) and
         (opts[:admission_policy] in [nil, :local_catalog] or is_function(opts[:admission_policy], 3)) and
         Keyword.get(opts, :admission_mode, :contract_bound) in [:trusted_dynamic, :contract_bound, :named_service] and
         (Keyword.get(opts, :admission_mode, :contract_bound) == :trusted_dynamic or
            (opts[:admission_policy] == :local_catalog and is_nil(opts[:principal_resolver]) and
             Keyword.get(opts, :admission_mode, :contract_bound) == :contract_bound) or
            is_function(opts[:admission_policy], 3)) and
         is_map(Keyword.get(opts, :labels, %{})) and
         is_map(Keyword.get(opts, :resource_facts, %{})) and
         Value.validate(Keyword.get(opts, :labels, %{})) == :ok and
         Value.validate(Keyword.get(opts, :resource_facts, %{})) == :ok and
         validate_ownership(Keyword.get(opts, :ownership, :attached)) == :ok do
      :ok
    else
      {:error, Error.new(:invalid_config, "Invalid endpoint startup options")}
    end
  end

  defp valid_limit?(value, low, high), do: is_integer(value) and value >= low and value <= high

  @impl true
  def init(opts) do
    case validate_options(opts) do
      :ok -> init_validated(opts)
      {:error, error} -> {:stop, error}
    end
  end

  defp init_validated(opts) do
    Process.flag(:trap_exit, true)
    binding = Keyword.fetch!(opts, :binding)
    binding_options = Keyword.fetch!(opts, :binding_options)
    authority = Keyword.fetch!(opts, :authority_id)
    worker_id = Keyword.fetch!(opts, :id)
    epoch = Keyword.get_lazy(opts, :authority_epoch, &id/0)
    ownership = Keyword.get(opts, :ownership, :attached)
    max_scopes = Keyword.get(opts, :max_scopes, 1_024)
    max_budget = Keyword.get(opts, :max_budget_ms, Request.maximum_budget_ms())

    with true <- Contract.id?(authority) and Contract.id?(worker_id) and Contract.id?(epoch),
         true <-
           is_integer(max_scopes) and max_scopes > 0 and is_integer(max_budget) and
             max_budget in 1..86_400_000,
         :ok <- validate_ownership(ownership),
         {:ok, connection, hello} <- connect(binding, binding_options, worker_id, ownership),
         {:ok, tasks, owns_tasks} <- tasks(opts) do
      identity = %{
        authority_id: authority,
        authority_epoch: epoch,
        worker_id: worker_id,
        incarnation_id: hello.incarnation_id
      }

      if match?({:owned, _}, ownership) do
        {:owned, custodian} = ownership

        :ok =
          Custodian.attach(
            custodian,
            self(),
            Map.put(identity, :launch_verified, Map.get(hello, :launch_verified, false))
          )
      end

      {:ok,
       %{
         identity: identity,
         binding: binding,
         binding_options: binding_options,
         connection: connection,
         capabilities: hello.capabilities,
         tasks: tasks,
         owns_tasks: owns_tasks,
         ownership: ownership,
         eligibility: if(Keyword.get(opts, :warmup), do: :warming, else: :ready),
         session_id: Map.get(hello, :session_id),
         binding_ref: Map.get(hello, :binding_ref),
         binding_monitor: monitor_source(hello),
         transport_state: :connected,
         catalog: opts[:catalog],
         principal_resolver: opts[:principal_resolver],
         admission_policy: opts[:admission_policy],
         admission_mode: Keyword.get(opts, :admission_mode, :contract_bound),
         labels: Keyword.get(opts, :labels, %{}),
         profile: Keyword.get(opts, :profile),
         resource_facts: Keyword.get(opts, :resource_facts, %{}),
         telemetry_sink: Keyword.get(opts, :telemetry_sink),
         subscribers: %{},
         observed_seq: 0,
         unresolved_cleanup_count: 0,
         warmup: Keyword.get(opts, :warmup),
         drain: nil,
         active: nil,
         publication: nil,
         scopes: %{},
         cleanup: [],
         max_scopes: max_scopes,
         max_budget_ms: max_budget
       }, {:continue, :warmup}}
    else
      false -> {:stop, :invalid_endpoint_configuration}
      {:error, error} -> {:stop, error}
    end
  end

  defp monitor_source(hello) do
    case Map.get(hello, :event_source) do
      pid when is_pid(pid) -> Process.monitor(pid)
      _ -> nil
    end
  end

  defp description(state, structural \\ false) do
    admission =
      case state.eligibility do
        :ready ->
          if(
            not structural and
              (state.active != nil or state.publication != nil or state.cleanup != []),
            do: :busy,
            else: :available
          )

        :draining ->
          :draining

        :quarantined ->
          :quarantined

        _ ->
          :unavailable
      end

    readiness =
      cond do
        state.transport_state != :connected -> :unready
        state.eligibility in [:ready, :draining] -> :workload_ready
        state.eligibility in [:warming, :warmup_failed] -> :protocol_ready
        true -> :unready
      end

    struct!(
      Eligibility,
      Map.merge(state.identity, %{
        session_id: state.session_id,
        catalog_id: state.catalog && state.catalog.id,
        observed_seq: state.observed_seq,
        transport_state: state.transport_state,
        lifecycle_phase: ownership_kind(state.ownership),
        readiness: readiness,
        admission: admission,
        capabilities: state.capabilities,
        labels: state.labels,
        profile: state.profile,
        resource_facts: state.resource_facts,
        environment_claims: Map.get(state.capabilities, "claims", %{}),
        cleanup_status: if(state.unresolved_cleanup_count > 0, do: :unresolved, else: :clean),
        unresolved_cleanup_count: state.unresolved_cleanup_count
      })
    )
  end

  defp publish(state) do
    state = %{state | observed_seq: state.observed_seq + 1}
    snapshot = description(state, true)

    Enum.each(state.subscribers, fn {token, {pid, _monitor}} ->
      send(pid, {:snakepit_eligibility, token, snapshot})
    end)

    Observation.emit(state.telemetry_sink, [:snakepit, :endpoint, :eligibility], %{}, %{
      worker_id: state.identity.worker_id,
      admission: snapshot.admission,
      readiness: snapshot.readiness
    })

    state
  end

  @impl true
  def handle_continue(:warmup, %{eligibility: :warming, warmup: warmup} = state) do
    request = %Request{
      request_id: id(),
      attempt_id: id(),
      trace: %Trace{trace_id: id(), span_id: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)},
      operation: Keyword.fetch!(warmup, :operation),
      requirements: Keyword.get(warmup, :requirements),
      budget_ms: Keyword.get(warmup, :budget_ms, 30_000)
    }

    deadline = now() + request.budget_ms
    with :ok <- Request.ingress(request),
         true <- request.budget_ms <= state.max_budget_ms,
         false <- match?(%Operation{namespace: "snakepit.resource"}, request.operation),
         :ok <- Requirements.satisfied?(request.requirements, description(state)),
         {:ok, decision} <- decide(request, :warmup, :warmup, self(), deadline, state) do
      {:noreply, dispatch(decision, nil, nil, state)}
    else
      _ -> {:noreply, publish(%{state | eligibility: :warmup_failed})}
    end
  end

  def handle_continue(:warmup, state), do: {:noreply, state}

  defp tasks(opts) do
    case Keyword.get(opts, :task_supervisor) do
      nil ->
        case Task.Supervisor.start_link() do
          {:ok, pid} -> {:ok, pid, true}
          error -> error
        end

      supervisor ->
        {:ok, supervisor, false}
    end
  end

  defp validate_hello(
         %{worker_id: worker_id, incarnation_id: incarnation, capabilities: capabilities},
         worker_id
       ) do
    if Contract.id?(incarnation) and is_map(capabilities),
      do: Value.validate(capabilities),
      else: {:error, Error.new(:invalid_peer, "Peer identity or capabilities are invalid")}
  end

  defp validate_hello(_, _),
    do: {:error, Error.new(:wrong_worker, "Handshake did not identify the configured worker")}

  defp connect(binding, options, worker_id, ownership) do
    result =
      case ownership do
        :attached ->
          binding.connect(options)

        {:owned, custodian} ->
          with true <-
                 Code.ensure_loaded?(binding) and function_exported?(binding, :connect_owned, 2),
               {:ok, secret} <- Custodian.launch_proof(custodian) do
            binding.connect_owned(options, secret)
          else
            _ -> {:error, Error.new(:owned_peer_unverified)}
          end
      end

    with {:ok, connection, hello} <- result do
      case validate_hello(hello, worker_id) do
        :ok ->
          if ownership == :attached or Map.get(hello, :launch_verified) == true do
            {:ok, connection, hello}
          else
            binding.disconnect(connection)
            {:error, Error.new(:owned_peer_unverified)}
          end

        {:error, _} = error ->
          binding.disconnect(connection)
          error
      end
    end
  end

  defp validate_ownership(:attached), do: :ok

  defp validate_ownership({:owned, custodian}) when is_atom(custodian) and not is_nil(custodian),
    do: :ok

  defp validate_ownership({:owned, {:via, module, _key}}) when is_atom(module), do: :ok
  defp validate_ownership(_), do: {:error, Error.new(:invalid_ownership)}

  @impl true
  def handle_call(
        {:confirm_publication, token},
        {owner, _},
        %{publication: %{token: token, owner: owner} = entry} = state
      ) do
    if state.transport_state == :connected and state.session_id == entry.session_id and
         now() < entry.deadline do
      {:reply, :ok, state |> clear_publication() |> maybe_cleanup() |> advance_drain()}
    else
      {:reply, {:error, Error.new(:resource_delivery_unknown)},
       quarantine(state, entry.outcome, :resource_delivery_unknown)}
    end
  end

  def handle_call({:confirm_publication, _}, _from, state),
    do: {:reply, {:error, Error.new(:stale_publication)}, state}

  def handle_call(:describe, _from, state), do: {:reply, {:ok, description(state)}, state}

  def handle_call({:subscribe, pid}, _from, state) when is_pid(pid) do
    token = make_ref()

    {:reply, {:ok, token, self(), description(state, true)},
     %{state | subscribers: Map.put(state.subscribers, token, {pid, Process.monitor(pid)})}}
  end

  def handle_call({:unsubscribe, token}, _from, state) do
    {entry, remaining} = Map.pop(state.subscribers, token)
    if entry, do: Process.demonitor(elem(entry, 1), [:flush])
    {:reply, :ok, %{state | subscribers: remaining}}
  end

  def handle_call({:drain, opts}, _from, %{eligibility: :ready} = state) do
    policy = Keyword.get(opts, :scope_policy, :wait)
    timeout = Keyword.get(opts, :timeout_ms, 30_000)

    if policy in [:wait, :close_scopes, :invalidate] and is_integer(timeout) and
         timeout in 1..86_400_000 do
      token = make_ref()
      timer = Process.send_after(self(), {:drain_deadline, token}, timeout)

      state =
        publish(%{
          state
          | eligibility: :draining,
            drain: %{policy: policy, timer: timer, token: token}
        })

      {:reply, :ok, advance_drain(state)}
    else
      {:reply, {:error, Error.new(:invalid_drain)}, state}
    end
  end

  def handle_call({:drain, _}, _from, state),
    do: {:reply, {:error, Error.new(:unavailable)}, state}

  def handle_call(:status, _from, state) do
    active =
      if state.active,
        do: %{
          request_id: state.active.attempt.request.request_id,
          attempt_id: state.active.attempt.request.attempt_id
        },
        else: nil

    {:reply,
     %{
       identity: state.identity,
       eligibility: state.eligibility,
       active: active,
       scope_count: map_size(state.scopes),
       ownership: ownership_kind(state.ownership),
       description: description(state),
       cleanup_status: description(state).cleanup_status,
       unresolved_cleanup_count: state.unresolved_cleanup_count
     }, state}
  end

  def handle_call(
        {:invoke, %{operation: %Operation{namespace: "snakepit.resource"}} = request, _owner,
         _submitted},
        _from,
        state
      ),
      do: {:reply, Outcome.rejected(request, :reserved_operation), state}

  def handle_call({:invoke, request, owner, submitted}, from, state),
    do: admit(request, owner, submitted, from, :invoke, state)

  def handle_call({:resource, action, request, owner, submitted}, from, state),
    do: admit(request, owner, submitted, from, action, state)

  def handle_call({:open_scope, owner_id, owner, opts, submitted}, from, state) do
    cond do
      not Contract.id?(owner_id) ->
        {:reply, {:error, Error.new(:invalid_owner)}, state}

      map_size(state.scopes) >= state.max_scopes ->
        {:reply, {:error, Error.new(:scope_limit)}, state}

      true ->
        scope =
          struct!(
            Scope,
            Map.merge(Snakepit.Worker.ResourceDomain.identity(state.identity), %{id: id(), owner_id: owner_id, generation: 0})
          )

        request = resource_request("open_scope", nil, %{"scope" => Scope.to_map(scope)}, opts)
        admit(request, owner, submitted, from, {:open_scope, scope}, state)
    end
  end

  def handle_call(:reconnect, _from, %{ownership: {:owned, _}} = state),
    do:
      {:reply,
       {:error,
        Error.new(
          :owned_restart_required,
          "Restart the owned supervision pair so its lifecycle claim is renewed"
        )}, state}

  def handle_call(:reconnect, _from, %{publication: publication} = state)
      when not is_nil(publication),
      do: {:reply, {:error, Error.new(:busy)}, state}

  def handle_call(:reconnect, _from, %{active: active} = state) when not is_nil(active),
    do: {:reply, {:error, Error.new(:busy)}, state}

  def handle_call(:reconnect, _from, %{transport_state: :connected} = state),
    do: {:reply, {:error, Error.new(:drain_required)}, state}

  def handle_call(:reconnect, _from, state) do
    if map_size(state.scopes) > 0 do
      {:reply, {:error, Error.new(:live_scopes, "Close scopes before reconnecting")}, state}
    else
      case state.binding.connect(state.binding_options) do
        {:ok, connection, hello} ->
          case validate_hello(hello, state.identity.worker_id) do
            :ok ->
              if state.eligibility in [:quarantined, :unavailable] and
                   hello.incarnation_id == state.identity.incarnation_id do
                disconnect_async(state, connection)

                {:reply,
                 {:error,
                  Error.new(
                    :quiescence_unproven,
                    "The same incarnation may still be executing; reconnect cannot establish safe reuse"
                  )}, state}
              else
                disconnect_async(state, state.connection)

                identity = %{
                  state.identity
                  | authority_epoch: id(),
                    incarnation_id: hello.incarnation_id
                }

                if state.binding_monitor, do: Process.demonitor(state.binding_monitor, [:flush])

                next = %{
                  state
                  | connection: connection,
                    capabilities: hello.capabilities,
                    identity: identity,
                    eligibility: if(state.warmup, do: :warming, else: :ready),
                    session_id: Map.get(hello, :session_id),
                    binding_ref: Map.get(hello, :binding_ref),
                    binding_monitor: monitor_source(hello),
                    transport_state: :connected,
                    unresolved_cleanup_count:
                      if(hello.incarnation_id == state.identity.incarnation_id,
                        do: state.unresolved_cleanup_count,
                        else: 0
                      ),
                    cleanup: []
                }

                {:reply, :ok, publish(next), {:continue, :warmup}}
              end

            {:error, error} ->
              disconnect_async(state, connection)
              {:reply, {:error, error}, state}
          end

        {:error, error} ->
          {:reply, {:error, error}, state}
      end
    end
  end

  defp admit(request, owner, submitted, from, action, state) do
    case Request.ingress(request) do
      :ok -> admit_valid(request, owner, submitted, from, action, state)
      {:error, error} -> {:reply, public_result(action, Outcome.rejected(request, error)), state}
    end
  end

  defp admit_valid(request, owner, submitted, from, action, state) do
    deadline = submitted + request.budget_ms
    request = %{request | budget_ms: request.budget_ms - max(0, now() - submitted)}

    result =
      cond do
        state.eligibility == :draining and
            (request.scope == nil or
               (state.drain.policy != :wait and action == :invoke)) ->
          {:error, Error.new(:draining)}

        state.eligibility not in [:ready, :draining] ->
          {:error,
           Error.new(
             if(state.eligibility == :quarantined, do: :quarantined, else: :target_unavailable)
           )}

        state.transport_state != :connected ->
          {:error, Error.new(:session_lost)}

        state.active != nil or state.publication != nil or state.cleanup != [] ->
          {:error, Error.new(:busy)}

        not is_pid(owner) or not Process.alive?(owner) ->
          {:error, Error.new(:caller_down)}

        request.budget_ms <= 0 ->
          {:error, Error.new(:deadline_exceeded)}

        request.budget_ms > state.max_budget_ms ->
          {:error, Error.new(:budget_limit)}

        true ->
          requirements =
            if action in [:close_scope, :release], do: nil, else: request.requirements

          with :ok <- Requirements.satisfied?(requirements, description(state)) do
            decide(request, action, owner, elem(from, 0), deadline, state)
          end
      end

    case result do
      {:ok, %Admitted{} = decision} ->
        {:noreply, dispatch(decision, owner, from, state)}

      {:error, error} ->
        outcome = Outcome.rejected(request, error)
        {:reply, public_result(action, outcome), state}
    end
  end

  # Installation, identity lookup and policy are trusted host inputs. Never
  # recover the principal from request data, caller options or a trace ID.
  defp principal(%{principal_resolver: nil}, _), do: {:ok, Principal.local()}
  defp principal(state, ingress) do
    with {:ok, subject} <- state.principal_resolver.(ingress),
         true <- Principal.valid?(subject) do
      {:ok, subject}
    else
      _ -> {:error, Error.new(:admission_denied)}
    end
  end

  defp decide(request, action, owner, sender, deadline, state) do
    cleanup = action in [:close_scope, :release]
    with :ok <- authorize_scope(request.scope, owner, state),
         :ok <- validate_handles(Request.input(request.operation), request.scope),
         {:ok, subject} <- if(cleanup, do: cleanup_subject(request.scope, state), else: principal(state, %{sender: sender, owner: owner})),
         :ok <- same_principal(request.scope, subject, state),
         {:ok, prepared} <- Catalog.prepare(state.catalog, request),
         :ok <- validate_handles(prepared.operation.payload, request.scope),
         :ok <- capability_allowed?(prepared.operation, state),
         :ok <- deployment_check(request, action, subject, prepared, state),
         true <- now() < deadline do
      {:ok, admitted(request, action, deadline, state, prepared, subject)}
    else
      {:error, %Error{}} = failure -> failure
      false -> {:error, Error.new(:deadline_exceeded)}
      _ -> {:error, Error.new(:admission_denied)}
    end
  rescue
    _ -> {:error, Error.new(:admission_denied)}
  catch
    _, _ -> {:error, Error.new(:admission_denied)}
  end

  # Only a validated owner on the dedicated cleanup path may use the original
  # principal after revocation. Opening a scope still requires current authority.
  defp same_principal(nil, _, _), do: :ok
  defp same_principal(%Scope{id: id}, subject, state) do
    if state.scopes[id].principal == subject, do: :ok, else: {:error, Error.new(:admission_denied)}
  end

  defp cleanup_subject(%Scope{id: id}, state), do: {:ok, state.scopes[id].principal}

  defp deployment_check(_, action, _, _, _) when action in [:close_scope, :release], do: :ok
  defp deployment_check(request, action, subject, prepared, state) do
    ordinary = action in [:invoke, :warmup]
    direct = is_nil(prepared.definition)
    cond do
      ordinary and direct and state.admission_mode == :contract_bound ->
        {:error, Error.new(:admission_denied)}
      not direct and state.admission_mode != :contract_bound ->
        {:error, Error.new(:admission_denied)}
      state.admission_policy == :local_catalog and ordinary and not direct ->
        Admission.local(request, Requirements.fence(description(state)),
          Admission.access(subject, prepared), state.catalog)
      state.admission_mode == :named_service and not ordinary ->
        {:error, Error.new(:admission_denied)}
      state.admission_mode == :trusted_dynamic and is_nil(state.admission_policy) and
          subject == Principal.local() and is_nil(state.principal_resolver) and
          (is_nil(request.requirements) or is_nil(request.requirements.isolation)) -> :ok
      true ->
        authority = Requirements.fence(description(state))
        access = Admission.access(subject, prepared)
        with policy when is_function(policy, 3) <- state.admission_policy,
             {:ok, evidence, grant} <- policy.(request, authority, access) do
          Admission.check(request, authority, access, evidence, grant)
        else
          _ -> {:error, Error.new(:admission_denied)}
        end
    end
  end

  defp capability_allowed?(operation, state) do
    case state.capabilities do
      %{"capability_schema" => "snakepit.capabilities/1", "operations" => ops} when is_map(ops) ->
        if Map.get(ops, operation.namespace) == true, do: :ok, else: {:error, Error.new(:capability_unsupported)}
      _ -> {:error, Error.new(:capability_unsupported)}
    end
  end

  defp authorize_scope(nil, _owner, _state), do: :ok

  defp authorize_scope(%Scope{} = scope, owner, state) do
    case Map.get(state.scopes, scope.id) do
      %{scope: stored, owner: ^owner} ->
        if Scope.valid_for?(scope, Snakepit.Worker.ResourceDomain.identity(state.identity)) and same_scope?(scope, stored),
          do: :ok,
          else: {:error, Error.new(:stale_scope)}

      nil ->
        {:error, Error.new(:stale_scope)}

      _ ->
        {:error, Error.new(:wrong_owner)}
    end
  end

  defp same_scope?(left, right),
    do: Map.delete(Map.from_struct(left), :pool) == Map.delete(Map.from_struct(right), :pool)

  defp validate_handles(%Handle{} = handle, scope) do
    if Handle.valid_for?(handle, scope), do: :ok, else: {:error, Error.new(:stale_handle)}
  end

  defp validate_handles(%Value.Extension{value: value}, scope), do: validate_handles(value, scope)
  defp validate_handles(%_{} = _value, _scope), do: :ok
  defp validate_handles(value, scope) when is_list(value), do: validate_children(value, scope)

  defp validate_handles(value, scope) when is_map(value),
    do: validate_children(Map.values(value), scope)

  defp validate_handles(_, _), do: :ok

  defp validate_children(children, scope) do
    Enum.reduce_while(children, :ok, fn value, :ok ->
      case validate_handles(value, scope) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp admitted(request, action, deadline, state, prepared, principal) do
    %Admitted{request: request, action: action, deadline: deadline, prepared: prepared, principal: principal,
              fence: Requirements.fence(description(state))}
  end

  # No queue or intervening receive between final admission and this handoff.
  defp dispatch(%Admitted{request: request, action: action, deadline: deadline,
                          fence: fence, prepared: prepared, principal: principal}, owner, from, state) do
    ^fence = Requirements.fence(description(state))
    {attempt, [:dispatch]} = Attempt.step(Attempt.new(request), :dispatch)
    monitor = if owner, do: Process.monitor(owner), else: nil
    binding = state.binding
    connection = state.connection

    task =
      Task.Supervisor.async_nolink(state.tasks, fn ->
        # A delayed task cannot restart the admitted time budget.
        case deadline - now() do
          remaining when remaining > 0 ->
            case binding.execute(connection, %{request | operation: prepared.operation, budget_ms: min(remaining, request.budget_ms)}) do
              %Outcome{} = raw ->
                # Peer data cannot attest its own validity or resource safety.
                receipt = %{raw | result_validity: :unchecked, resource_safety: :unassessed}
                if Outcome.valid_for?(receipt, request),
                  do: Settlement.assess(receipt, prepared.definition), else: {:error, :possibly_dispatched, Error.new(:invalid_reply)}
              other -> other
            end
          _ -> {:error, :not_dispatched, Error.new(:deadline_exceeded)}
        end
      end)

    timer = Process.send_after(self(), {:request_deadline, task.ref}, max(0, deadline - now()))

    %{
      state
      | active: %{
          attempt: attempt,
          principal: principal,
          task: task,
          timer: timer,
          deadline: deadline,
          owner: owner,
          owner_monitor: monitor,
          from: from,
          action: action
        }
    }
  end

  @impl true
  def handle_info({ref, result}, %{active: %{task: %{ref: ref}}} = state) do
    Process.demonitor(ref, [:flush])

    event =
      case result do
        %Outcome{} = outcome ->
          if valid_outcome?(outcome) and Outcome.valid_for?(outcome, state.active.attempt.request) and
               (outcome.worker == Map.take(state.identity, [:worker_id, :incarnation_id]) or
                  (is_nil(outcome.worker) and is_nil(state.session_id))) and
               valid_result_for_attempt?(outcome, state.active),
             do: {:reply, outcome},
             else: {:fail, :invalid_reply}

        {:error, :not_dispatched, %Error{} = error} ->
          {:not_dispatched, error}

        {:error, :possibly_dispatched, %Error{} = error} ->
          {:fail, error}

        _ ->
          {:fail, :invalid_binding_result}
      end

    {:noreply, settle(state, event)}
  end

  def handle_info(
        {:publication_deadline, token},
        %{publication: %{token: token} = entry} = state
      ),
      do: {:noreply, quarantine(state, entry.outcome, :resource_delivery_unknown)}

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{publication: %{monitor: ref} = entry} = state
      ),
      do: {:noreply, quarantine(state, entry.outcome, :resource_delivery_unknown)}

  def handle_info({:request_deadline, ref}, %{active: %{task: %{ref: ref}}} = state) do
    Task.shutdown(state.active.task, :brutal_kill)
    {:noreply, settle(state, :deadline)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{active: %{owner_monitor: ref}} = state) do
    Task.shutdown(state.active.task, :brutal_kill)
    {:noreply, settle(state, :caller_down)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{active: %{task: %{ref: ref}}} = state),
    do: {:noreply, settle(state, {:fail, :binding_task_down})}

  def handle_info({:snakepit_custody_lost, pid}, %{ownership: {:owned, custodian}} = state) do
    if GenServer.whereis(custodian) == pid do
      state = clear_publication(state)
      Enum.each(state.scopes, fn {_, entry} -> Process.demonitor(entry.monitor, [:flush]) end)
      disconnect_async(state, state.connection)

      {:noreply,
       publish(%{
         state
         | eligibility: :quarantined,
           transport_state: :session_lost,
           unresolved_cleanup_count:
             state.unresolved_cleanup_count + map_size(state.scopes) + length(state.cleanup),
           scopes: %{},
           cleanup: []
       })}
    else
      {:noreply, state}
    end
  end

  def handle_info({:snakepit_binding_event, ref, {:session_lost, fence}}, state) do
    if ref != nil and ref == state.binding_ref and fence["worker_id"] == state.identity.worker_id and
         fence["incarnation_id"] == state.identity.incarnation_id and
         fence["session_id"] == state.session_id,
       do: {:noreply, lose_binding(state)},
       else: {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{binding_monitor: ref} = state)
      when is_reference(ref),
      do: {:noreply, lose_binding(state)}

  def handle_info(
        {:drain_deadline, token},
        %{eligibility: :draining, drain: %{token: token}} = state
      ) do
    # A deadline does not assert cessation. Active work must settle separately.
    state = %{state | drain: %{state.drain | policy: :invalidate}}
    {:noreply, advance_drain(state)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    subscribers =
      Map.reject(state.subscribers, fn {_token, {_pid, monitor}} -> monitor == ref end)

    state = %{state | subscribers: subscribers}
    {expired, live} = Enum.split_with(state.scopes, fn {_id, entry} -> entry.monitor == ref end)
    cleanup = Enum.map(expired, fn {_id, entry} -> {entry.scope, entry.trace} end)
    state = %{state | scopes: Map.new(live), cleanup: state.cleanup ++ cleanup}
    {:noreply, state |> maybe_cleanup() |> advance_drain()}
  end

  def handle_info({:EXIT, pid, reason}, %{tasks: pid} = state),
    do: {:stop, {:task_supervisor_down, reason}, state}

  def handle_info(_, state), do: {:noreply, state}

  defp publishes_resource?(%{action: {:open_scope, _}}, %Outcome{status: :completed, error: nil}),
    do: true

  defp publishes_resource?(_, %Outcome{status: :completed, error: nil, value: value}),
    do: contains_handle?(value)

  defp publishes_resource?(_, _), do: false

  defp contains_handle?(%Handle{}), do: true
  defp contains_handle?(%Value.Extension{value: value}), do: contains_handle?(value)
  defp contains_handle?(%_{}), do: false
  defp contains_handle?(value) when is_list(value), do: Enum.any?(value, &contains_handle?/1)

  defp contains_handle?(value) when is_map(value),
    do: Enum.any?(Map.values(value), &contains_handle?/1)

  defp contains_handle?(_), do: false

  defp publication_failure(active, outcome) do
    if match?({:open_scope, _}, active.action),
      do:
        {:error,
         Error.new(:scope_open_unknown, "Scope delivery was not confirmed", %{
           "request_id" => outcome.request_id,
           "attempt_id" => outcome.attempt_id
         })},
      else: Outcome.unknown(active.attempt.request, :resource_delivery_unknown)
  end

  defp publish_result(state, active, outcome, result) do
    if state.eligibility in [:ready, :draining] and state.transport_state == :connected and
         now() < active.deadline and Process.alive?(active.owner) do
      token = make_ref()
      endpoint = self()
      failure = publication_failure(active, outcome)

      confirm = fn delivered ->
        try do
          case GenServer.call(endpoint, {:confirm_publication, token}, :infinity) do
            :ok -> delivered
            _ -> failure
          end
        catch
          :exit, _ -> failure
        end
      end

      entry = %{
        token: token,
        owner: active.owner,
        monitor: Process.monitor(active.owner),
        timer:
          Process.send_after(
            self(),
            {:publication_deadline, token},
            max(1, active.deadline - now())
          ),
        deadline: active.deadline,
        session_id: state.session_id,
        outcome: outcome
      }

      GenServer.reply(active.from, %Publication{
        owner: active.owner,
        result: result,
        confirm: confirm
      })

      %{state | publication: entry}
    else
      GenServer.reply(active.from, publication_failure(active, outcome))
      quarantine(state, outcome, :resource_delivery_unknown)
    end
  end

  defp clear_publication(%{publication: nil} = state), do: state

  defp clear_publication(%{publication: entry} = state) do
    Process.cancel_timer(entry.timer)
    Process.demonitor(entry.monitor, [:flush])
    %{state | publication: nil}
  end

  defp valid_outcome?(%Outcome{error: nil, value: value}), do: Value.validate(value) == :ok

  defp valid_outcome?(%Outcome{error: %Error{} = error}),
    do:
      is_binary(error.message) and byte_size(error.message) <= 4096 and
        Value.validate(error.details) == :ok

  defp valid_outcome?(_), do: false

  defp valid_result_for_attempt?(outcome, active) do
    resource = active.action not in [:invoke, :warmup]

    nil_resource_result =
      not resource or outcome.status != :completed or outcome.error != nil or
        is_nil(outcome.value)

    nil_resource_result and validate_handles(outcome.value, active.attempt.request.scope) == :ok
  end

  defp settle(state, event) do
    active = state.active
    {attempt, _effects} = Attempt.step(active.attempt, event)
    outcome = %{attempt.outcome | worker: Map.take(state.identity, [:worker_id, :incarnation_id])}
    Process.cancel_timer(active.timer)
    if active.owner_monitor, do: Process.demonitor(active.owner_monitor, [:flush])
    state = %{state | active: nil}

    state =
      if state.eligibility == :quarantined and match?({:open_scope, _}, active.action),
        do: %{state | unresolved_cleanup_count: state.unresolved_cleanup_count + 1},
        else: apply_resource_result(active, outcome, state)

    cleanup_failed =
      (active.action in [:close_scope, :cleanup] and
         (outcome.status == :unknown or (outcome.status == :completed and outcome.error != nil))) or
        (outcome.status == :completed and outcome.error != nil and is_map(outcome.error.details) and
           outcome.error.details["cleanup_status"] == "failed")

    state =
      if active.action == :cleanup and (outcome.status != :completed or outcome.error != nil) do
        # Ownerless cleanup remains an obligation, not a usable scope.
        %{state | unresolved_cleanup_count: state.unresolved_cleanup_count + 1}
      else
        state
      end

    state =
      cond do
        outcome.status == :unknown or outcome.resource_safety == :quarantine or cleanup_failed ->
          quarantine(state, outcome)

        state.transport_state != :connected or
            (outcome.status == :rejected and outcome.error.code in [:session_lost, "session_lost"]) ->
          lose_binding(state)

        active.action == :cleanup and outcome.status == :rejected ->
          quarantine(state, outcome)

        active.action == :warmup ->
          publish(%{
            state
            | eligibility:
                if(outcome.status == :completed and is_nil(outcome.error),
                  do: :ready,
                  else: :warmup_failed
                )
          })

        true ->
          state
      end

    Observation.emit(state.telemetry_sink, [:snakepit, :endpoint, :settlement], %{}, %{
      request_id: outcome.request_id,
      attempt_id: outcome.attempt_id,
      status: outcome.status
    })

    state =
      if active.from do
        result = public_result(active.action, outcome)

        if publishes_resource?(active, outcome) do
          publish_result(state, active, outcome, result)
        else
          GenServer.reply(active.from, result)
          state
        end
      else
        state
      end

    state |> maybe_cleanup() |> advance_drain()
  end

  defp apply_resource_result(
         %{action: {:open_scope, scope}, owner: owner, principal: principal, attempt: attempt},
         %Outcome{status: :completed, error: nil},
         state
       ) do
    entry = %{
      scope: scope,
      principal: principal,
      owner: owner,
      monitor: Process.monitor(owner),
      trace: attempt.request.trace
    }

    %{state | scopes: Map.put(state.scopes, scope.id, entry)}
  end

  defp apply_resource_result(
         %{action: :close_scope, attempt: %{request: %{scope: scope}}},
         %Outcome{status: :completed, error: nil},
         state
       ),
       do: drop_scope(state, scope.id)

  defp apply_resource_result(_, _, state), do: state

  defp public_result({:open_scope, scope}, %Outcome{status: :completed, error: nil}),
    do: {:ok, scope}

  defp public_result({:open_scope, _}, %Outcome{status: :unknown} = outcome),
    do:
      {:error,
       Error.new(:scope_open_unknown, "Guest scope creation may have completed", %{
         "request_id" => outcome.request_id,
         "attempt_id" => outcome.attempt_id,
         "trace_id" => outcome.trace.trace_id
       })}

  defp public_result({:open_scope, _}, %Outcome{error: error}), do: {:error, error}
  defp public_result(_, outcome), do: outcome

  defp drop_scope(state, scope_id) do
    case Map.pop(state.scopes, scope_id) do
      {nil, _} ->
        state

      {entry, remaining} ->
        Process.demonitor(entry.monitor, [:flush])
        %{state | scopes: remaining}
    end
  end

  defp retire_owned(custodian, reason) do
    try do
      Custodian.retire(custodian, reason)
    catch
      :exit, _ -> :ok
    end
  end

  defp quarantine(state, outcome, delivery_reason \\ nil) do
    state = clear_publication(state)
    Enum.each(state.scopes, fn {_id, entry} -> Process.demonitor(entry.monitor, [:flush]) end)
    disconnect_async(state, state.connection)

    case state.ownership do
      {:owned, custodian} ->
        retire_owned(custodian, %{
          error: if(delivery_reason, do: Error.new(delivery_reason), else: outcome.error),
          trace: outcome.trace,
          request_id: outcome.request_id,
          attempt_id: outcome.attempt_id
        })

      :attached ->
        :ok
    end

    publish(%{
      state
      | eligibility: :quarantined,
        transport_state: :session_lost,
        unresolved_cleanup_count:
          state.unresolved_cleanup_count + map_size(state.scopes) + length(state.cleanup),
        scopes: %{},
        cleanup: []
    })
  end

  defp lose_binding(
         %{eligibility: eligibility, active: nil, transport_state: :session_lost} = state
       )
       when eligibility in [:quarantined, :unavailable], do: state

  defp lose_binding(%{eligibility: :quarantined} = state), do: state
  defp lose_binding(%{eligibility: :drained} = state), do: state

  defp lose_binding(%{active: active} = state) when not is_nil(active),
    do: publish(%{state | transport_state: :session_lost})

  defp lose_binding(%{publication: entry} = state) when not is_nil(entry),
    do: quarantine(state, entry.outcome, :resource_delivery_unknown)

  defp lose_binding(state) do
    Enum.each(state.scopes, fn {_, entry} -> Process.demonitor(entry.monitor, [:flush]) end)
    disconnect_async(state, state.connection)

    if match?({:owned, _}, state.ownership) do
      {:owned, custodian} = state.ownership
      retire_owned(custodian, %{error: Error.new(:session_lost)})
    end

    publish(%{
      state
      | eligibility: :unavailable,
        transport_state: :session_lost,
        unresolved_cleanup_count:
          state.unresolved_cleanup_count + map_size(state.scopes) + length(state.cleanup),
        scopes: %{},
        cleanup: []
    })
  end

  defp advance_drain(
         %{eligibility: :draining, active: nil, publication: nil, drain: drain} = state
       ) do
    cond do
      drain.policy == :invalidate ->
        finish_drain(state)

      drain.policy == :close_scopes and map_size(state.scopes) > 0 ->
        entries = Map.values(state.scopes)
        Enum.each(entries, &Process.demonitor(&1.monitor, [:flush]))

        maybe_cleanup(%{
          state
          | scopes: %{},
            cleanup: state.cleanup ++ Enum.map(entries, &{&1.scope, &1.trace})
        })

      map_size(state.scopes) == 0 and state.cleanup == [] ->
        finish_drain(state)

      true ->
        state
    end
  end

  defp advance_drain(state), do: state

  defp finish_drain(state) do
    Process.cancel_timer(state.drain.timer)

    if state.drain.policy != :invalidate and state.scopes == %{} and state.cleanup == [] and
         state.transport_state == :connected do
      disconnect_async(state, state.connection, :clean)

      if match?({:owned, _}, state.ownership) do
        {:owned, custodian} = state.ownership
        retire_owned(custodian, %{reason: :drained})
      end

      publish(%{state | drain: nil, eligibility: :drained, transport_state: :session_lost})
    else
      lose_binding(%{state | drain: nil})
    end
  end

  defp maybe_cleanup(
         %{
           active: nil,
           publication: nil,
           eligibility: eligibility,
           transport_state: :connected,
           cleanup: [{scope, trace} | remaining]
         } = state
       )
       when eligibility in [:ready, :draining] do
    request =
      resource_request(
        "close_scope",
        scope,
        %{"scope" => Scope.to_map(scope), "reason" => "owner_down"},
        trace: trace
      )

    # Only the endpoint's owner-loss queue may authorize this close.
    close = admitted(request, :cleanup, now() + request.budget_ms, state,
      %Catalog.Prepared{operation: request.operation}, nil)
    dispatch(close, nil, nil, %{state | cleanup: remaining})
  end

  defp maybe_cleanup(state), do: state

  defp disconnect_async(state, connection, mode \\ :abandon) do
    binding = state.binding

    Task.Supervisor.start_child(state.tasks, fn ->
      if mode == :abandon and function_exported?(binding, :abandon, 1),
        do: binding.abandon(connection),
        else: binding.disconnect(connection)
    end)

    :ok
  end

  defp ownership_kind(:attached), do: :attached
  defp ownership_kind({:owned, _}), do: :owned

  defp resource_request(name, scope, payload, opts),
    do: Request.resource(name, scope, payload, resource_ids(opts))

  @impl true
  def format_status(status), do: Map.put(status, :state, :redacted_endpoint)

  @impl true
  def terminate(_reason, state) do
    # Best effort only. Lifecycle's independent monitor owns reclamation after a crash.
    if state.owns_tasks, do: Process.exit(state.tasks, :shutdown)
    :ok
  end

  defp resource_ids(opts) do
    opts
    |> Keyword.put_new_lazy(:request_id, &id/0)
    |> Keyword.put_new_lazy(:attempt_id, &id/0)
    |> Keyword.put_new_lazy(:trace, fn -> %Snakepit.Core.Trace{trace_id: id(), span_id: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)} end)
  end
end
