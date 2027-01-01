defmodule Snakepit.Worker.Endpoint do
  @moduledoc """
  Independently startable, serial execution authority for one guest incarnation.

  This serial reference models bounded pure policy snapshots only. Dynamic
  lookups use Admission.Policy outside the serialized session control loop.
  A direct call starts no pool and has no hidden admission queue. Caller identity
  is local metadata. The original caller submits after checkout.
  Unknown results quarantine the endpoint. Killing a task is not evidence that
  guest execution stopped. OS reclamation belongs to a separate Custodian.
  """
  use GenServer
  @behaviour Snakepit.Core.Service
  alias Snakepit.Inbox
  alias Snakepit.Worker.{Observation, Publication, ResourceDomain}
  alias Snakepit.Worker.Endpoint.Connections

  alias Snakepit.Core.{
    Admission,
    Authority,
    Catalog,
    Contract,
    Eligibility,
    Error,
    Handle,
    Operation,
    Outcome,
    Principal,
    Request,
    Requirements,
    Scope,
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

  @doc """
  Start the supervised authority and wait at most its original readiness budget.

  For an attached Guest, call prepare_options/1 once in the stable host and
  reuse those options on every restart. child_spec/1 does this for supervision.

  A returned PID identifies the live authority, including an unready authority
  whose connection effect is still retiring. Readiness is advertised separately
  by describe/status and subscriptions. Expiry never replaces or hides that
  owner, and a late connection cannot revive its original readiness attempt.
  """
  def start_link(opts) do
    budget = if Keyword.keyword?(opts), do: Keyword.get(opts, :start_timeout, 10_000), else: nil

    if valid_limit?(budget, 1, 3_600_000) and
         (opts[:binding] != Snakepit.Binding.Guest or
            match?(%Connections.Prepared{}, opts[:connection_owner])) do
      limit = now() + min(10_000, budget)
      {original, opts} = Keyword.pop(opts, :original_end, limit)
      start_endpoint(prepare_options(opts), min(limit, original))
    else
      {:error, Error.new(:invalid_config)}
    end
  end

  defp start_endpoint(opts, deadline) do
    case GenServer.start_link(
           __MODULE__,
           {opts, deadline},
           Keyword.take(opts, [:name]) |> Keyword.put(:timeout, max(1, deadline - now()))
         ) do
      {:ok, pid} = started ->
        try do
          GenServer.call(pid, {:startup, deadline}, max(1, deadline - now()) + 100)
        catch
          :exit, _ -> :unready
        end

        if Process.alive?(pid), do: started, else: {:error, :startup_owner_down}

      error ->
        error
    end
  end

  def child_spec(opts) do
    opts = prepare_options(opts)

    %{
      id: {__MODULE__, Keyword.fetch!(opts, :id)},
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent,
      type: :worker
    }
  end

  @doc "Prepare restart-stable diagnostics and attached-Session admission in the host."
  def prepare_options(opts),
    do:
      opts
      |> Connections.prepare()
      |> Keyword.update(:telemetry_sink, nil, &Observation.prepare/1)

  @impl Snakepit.Core.Service
  def invoke(server, %Request{} = request, opts \\ []) do
    call(server, :invoke, request, opts)
  end

  @impl Snakepit.Core.Service
  def open_scope(server, owner_id, opts \\ []) do
    request = resource_request("open_scope", nil, %{}, opts)

    if Contract.id?(owner_id),
      do: call(server, {:open_scope, owner_id}, request, opts),
      else: {:error, Error.new(:invalid_owner)}
  end

  @impl Snakepit.Core.Service
  def close_scope(server, %Scope{} = scope, opts \\ []) do
    request = resource_request("close_scope", scope, %{"scope" => Scope.to_map(scope)}, opts)
    call(server, :close_scope, request, opts)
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
      do: call(server, :release, request, opts),
      else: Outcome.rejected(request, :stale_handle)
  end

  @impl Snakepit.Core.Service
  def describe(server), do: GenServer.call(server, :describe)
  @impl Snakepit.Core.Service
  def subscribe(server, subscriber) when is_pid(subscriber) and node(subscriber) == node() do
    case Inbox.call(server, {__MODULE__, :observers}, {:subscribe, subscriber}, now() + 5000) do
      {:reply, answer} -> answer
      _ -> {:error, Error.new(:observer_inlet_unavailable)}
    end
  end

  def subscribe(_, _), do: {:error, Error.new(:invalid_subscriber)}
  @impl Snakepit.Core.Service
  def unsubscribe(server, token), do: GenServer.call(server, {:unsubscribe, token})
  def drain(server, opts \\ []), do: GenServer.call(server, {:drain, opts})

  def status(server), do: GenServer.call(server, :status)
  def reconnect(server), do: GenServer.call(server, :reconnect, 10_500)

  @doc """
  Submit bounded sufficient reclamation evidence for the one retained original
  domain. The installed host verifier authenticates the caller and original
  release predicate; there is no default verifier or debt-transfer mechanism.
  Caller timeout leaves the single control task and its inlet charged until
  actual completion. A late sufficient receipt may release that exact debt,
  without changing any invocation result or asserting rollback of its effects.
  """
  def reconcile_cleanup(server, original_fence, evidence) do
    with true <- cleanup_input?(original_fence, evidence),
         pid when is_pid(pid) and node(pid) == node() <- GenServer.whereis(server),
         {_, budget} when is_integer(budget) <-
           :erlang.process_info(pid, {:dictionary, {__MODULE__, :cleanup_budget}}) do
      end_at = now() + budget

      case Inbox.call(server, {__MODULE__, :cleanup}, {original_fence, evidence, end_at}, end_at) do
        {:reply, result} -> result
        :full -> {:error, Error.new(:cleanup_pending)}
        _ -> {:error, Error.new(:cleanup_unconfirmed)}
      end
    else
      _ -> {:error, Error.new(:invalid_cleanup_evidence)}
    end
  end

  defp cleanup_input?(fence, evidence),
    do:
      is_map(fence) and not is_struct(fence) and is_map(evidence) and not is_struct(evidence) and
        Value.validate(fence, max_depth: 4, max_items: 32, max_bytes: 2048) == :ok and
        Value.validate(evidence, max_depth: 4, max_items: 64, max_bytes: 4096) == :ok

  defp call(server, action, request, opts) do
    submitted = now()
    owner = caller(opts)

    with :ok <- Request.ingress(request),
         true <- is_pid(owner) and node(owner) == node() do
      message = {action, request, owner, submitted}

      case Inbox.call(server, __MODULE__, message, submitted + request.budget_ms) do
        {:reply, answer} -> Publication.accept(answer)
        :full -> public_result(action, Outcome.rejected(request, :busy))
        :unavailable -> public_result(action, Outcome.rejected(request, :target_unavailable))
        {:lost, reason} -> public_result(action, Outcome.unknown(request, reason))
      end
    else
      false -> public_result(action, Outcome.rejected(request, :invalid_owner))
      {:error, error} -> public_result(action, Outcome.rejected(request, error))
    end
  end

  defp caller(opts), do: Keyword.get(opts, :caller, self())
  defp now, do: System.monotonic_time(:millisecond)
  defp id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  defp installed?(%Catalog{entries: entries})
       when is_map(entries) and map_size(entries) in 1..4096 do
    Enum.all?(entries, fn {ref, definition} ->
      adapter = definition.adapter

      definition.ref == ref and is_atom(adapter) and adapter not in [nil, false, true]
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
      :task_supervisor,
      :cleanup_verifier,
      :cleanup_verification_ms,
      :connection_owner
    ]

    if endpoint_options?(opts, keys) and
         transport_options?(opts) and
         limits?(opts) and
         admission_options?(opts) and
         metadata?(opts) and
         (is_nil(opts[:cleanup_verifier]) or is_function(opts[:cleanup_verifier], 3)) and
         valid_limit?(Keyword.get(opts, :cleanup_verification_ms, 8000), 1, 8000) and
         validate_ownership(Keyword.get(opts, :ownership, :attached)) == :ok do
      :ok
    else
      {:error, Error.new(:invalid_config, "Invalid endpoint startup options")}
    end
  end

  defp endpoint_options?(opts, keys) do
    Keyword.keyword?(opts) and Enum.uniq(Keyword.keys(opts)) == Keyword.keys(opts) and
      Enum.all?(Keyword.keys(opts), &(&1 in keys)) and
      Contract.id?(opts[:authority_id]) and Contract.id?(opts[:id]) and
      (not Keyword.has_key?(opts, :authority_epoch) or Contract.id?(opts[:authority_epoch]))
  end

  defp transport_options?(opts) do
    is_atom(opts[:binding]) and opts[:binding] not in [nil, false, true] and
      Keyword.has_key?(opts, :binding_options) and not is_nil(opts[:binding_options])
  end

  defp limits?(opts) do
    valid_limit?(Keyword.get(opts, :max_scopes, 1_024), 1, 4_096) and
      valid_limit?(
        Keyword.get(opts, :max_budget_ms, Request.maximum_budget_ms()),
        1,
        Request.maximum_budget_ms()
      ) and
      valid_limit?(Keyword.get(opts, :start_timeout, 60_000), 1, 3_600_000)
  end

  defp metadata?(opts) do
    is_map(Keyword.get(opts, :labels, %{})) and
      is_map(Keyword.get(opts, :resource_facts, %{})) and
      Value.validate(Keyword.get(opts, :labels, %{})) == :ok and
      Value.validate(Keyword.get(opts, :resource_facts, %{})) == :ok
  end

  defp admission_options?(opts) do
    policy = opts[:admission_policy]
    resolver = opts[:principal_resolver]

    (is_nil(resolver) or is_function(resolver, 1)) and
      admission_mode?(opts, policy, resolver)
  end

  defp admission_mode?(opts, policy, resolver) do
    case Keyword.get(opts, :admission_mode, :contract_bound) do
      :contract_bound ->
        installed?(opts[:catalog]) and local_or_explicit?(policy, resolver)

      :constrained_service ->
        is_nil(opts[:catalog]) and is_function(policy, 3)

      :trusted_dynamic ->
        is_nil(opts[:catalog]) and is_function(policy, 3)

      _ ->
        false
    end
  end

  defp local_or_explicit?(policy, resolver),
    do: is_function(policy, 3) or (policy == :local_catalog and is_nil(resolver))

  defp application_fence(hello, identity) do
    if hello[:fence] do
      true =
        hello.fence["authority_id"] == identity.authority_id and
          hello.fence["authority_epoch"] == identity.authority_epoch
    end

    Map.get(hello, :fence) ||
      %{
        "worker_id" => identity.worker_id,
        "authority_id" => identity.authority_id,
        "authority_epoch" => identity.authority_epoch,
        "domain_epoch" => identity.incarnation_id,
        "incarnation_id" => identity.incarnation_id,
        "session_id" => Map.get(hello, :session_id),
        "custody_ref" => nil
      }
  end

  defp cleanup_admit(state, slot, wake) do
    case Inbox.take(state.cleanup_inbox, slot, wake) do
      {owner, {ref, {fence, evidence, end_at}}} ->
        from = {owner, [:alias | ref]}

        selected =
          with true <-
                 cleanup_input?(fence, evidence) and now() < end_at and Process.alive?(owner),
               true <-
                 state.cleanup_reconciliation == nil and is_function(state.cleanup_verifier, 3),
               domain when is_map(domain) <- state.prior_domain_debt,
               true <- fence === domain.fence do
            {:ok, domain}
          else
            _ -> {:error, Error.new(:cleanup_unconfirmed)}
          end

        case selected do
          {:ok, domain} ->
            verifier = state.cleanup_verifier
            resolver = state.principal_resolver

            task =
              Task.Supervisor.async_nolink(state.tasks, fn ->
                try do
                  with true <- now() < end_at,
                       {:ok, subject} <-
                         principal(%{principal_resolver: resolver}, %{sender: owner, owner: owner}),
                       true <- now() < end_at do
                    case verifier.(domain, evidence, subject) do
                      :complete -> :complete
                      _ -> :insufficient
                    end
                  else
                    _ -> :insufficient
                  end
                rescue
                  _ -> :insufficient
                catch
                  _, _ -> :insufficient
                end
              end)

            timer =
              Process.send_after(
                self(),
                {:cleanup_verification_deadline, task.ref},
                max(0, end_at - now())
              )

            entry = %{
              task: task,
              timer: timer,
              monitor: Process.monitor(owner),
              from: from,
              domain: domain,
              slot: slot,
              deadline: end_at,
              expired: false,
              verdict: :pending
            }

            {:noreply, %{state | cleanup_reconciliation: entry}}

          error ->
            {table, _} = state.cleanup_inbox
            Inbox.release(table, slot)
            GenServer.reply(from, error)
            {:noreply, state}
        end

      {owner, {ref, _}} ->
        {table, _} = state.cleanup_inbox
        Inbox.release(table, slot)
        GenServer.reply({owner, [:alias | ref]}, {:error, Error.new(:invalid_cleanup_evidence)})
        {:noreply, state}

      nil ->
        {:noreply, state}
    end
  end

  defp valid_limit?(value, low, high), do: is_integer(value) and value >= low and value <= high

  @impl true
  def init({opts, deadline}) do
    case validate_options(opts) do
      :ok -> init_validated(opts, deadline)
      {:error, error} -> {:stop, error}
    end
  end

  defp init_validated(opts, deadline) do
    Process.flag(:trap_exit, true)
    binding = Keyword.fetch!(opts, :binding)
    binding_options = Keyword.fetch!(opts, :binding_options)
    authority = Keyword.fetch!(opts, :authority_id)
    worker_id = Keyword.fetch!(opts, :id)
    epoch = Keyword.get_lazy(opts, :authority_epoch, &id/0)

    binding_options =
      if binding == Snakepit.Binding.Guest,
        do: Map.merge(binding_options, %{authority_id: authority, authority_epoch: epoch}),
        else: binding_options

    ownership = Keyword.get(opts, :ownership, :attached)
    Process.put({__MODULE__, :cleanup_budget}, Keyword.get(opts, :cleanup_verification_ms, 8000))

    with {:ok, generation} <- Connections.claim(opts[:connection_owner], deadline),
         {:ok, tasks, owns_tasks} <- tasks(opts) do
      state = %{
        identity: %{
          authority_id: authority,
          authority_epoch: epoch,
          worker_id: worker_id,
          incarnation_id: nil
        },
        inbox: Inbox.install(__MODULE__, 1),
        observer_inbox: Inbox.install({__MODULE__, :observers}, 64),
        cleanup_inbox: Inbox.install({__MODULE__, :cleanup}, 1),
        cleanup_verifier: opts[:cleanup_verifier],
        cleanup_reconciliation: nil,
        application_fence: nil,
        original_provider_evidence: nil,
        binding: binding,
        binding_options: binding_options,
        connection: nil,
        connection_generation: generation,
        capabilities: %{},
        tasks: tasks,
        owns_tasks: owns_tasks,
        ownership: ownership,
        custody_lost: false,
        custody_retirement: nil,
        eligibility: :starting,
        session_id: nil,
        binding_ref: nil,
        binding_monitor: nil,
        transport_state: :connecting,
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
        prior_domain_debt: nil,
        recent_attempt: nil,
        control_close: nil,
        connection_task: nil,
        disconnects: %{},
        warmup: Keyword.get(opts, :warmup),
        drain: nil,
        active: nil,
        retiring_active: nil,
        preparation: nil,
        publication: nil,
        scopes: %{},
        cleanup: [],
        max_scopes: Keyword.get(opts, :max_scopes, 1_024),
        max_budget_ms: Keyword.get(opts, :max_budget_ms, Request.maximum_budget_ms()),
        connect_timeout_ms: min(10_000, Keyword.get(opts, :start_timeout, 10_000)),
        startup: %{deadline: deadline, waiter: nil, result: nil, expired: false}
      }

      {:ok, start_connection(state, binding_options, nil, deadline, :initial)}
    else
      {:error, error} -> {:stop, error}
    end
  end

  defp startup_result(state, result) do
    original = state.startup.result || result
    if state.startup.waiter, do: GenServer.reply(state.startup.waiter, original)
    %{state | startup: %{state.startup | waiter: nil, result: original}}
  end

  defp install_initial(state, connection, hello) do
    identity = %{
      state.identity
      | authority_epoch: Map.get(hello, :authority_epoch, state.identity.authority_epoch),
        incarnation_id: hello.incarnation_id
    }

    state = %{
      state
      | identity: identity,
        connection: connection,
        capabilities: hello.capabilities,
        application_fence: application_fence(hello, identity),
        original_provider_evidence: Map.get(hello, :original_identity),
        eligibility: if(state.warmup, do: :warming, else: :ready),
        session_id: Map.get(hello, :session_id),
        binding_ref: Map.get(hello, :binding_ref),
        binding_monitor: monitor_source(hello),
        transport_state: :connected
    }

    {:noreply, state |> startup_result(:ok) |> publish(), {:continue, :warmup}}
  end

  defp monitor_source(hello) do
    case Map.get(hello, :event_source) do
      pid when is_pid(pid) -> Process.monitor(pid)
      _ -> nil
    end
  end

  defp description(state, structural \\ false) do
    admission =
      admission_status(state, structural)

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
        cleanup_status: if(debt_count(state) > 0, do: :unresolved, else: :clean),
        unresolved_cleanup_count: debt_count(state)
      })
    )
  end

  defp debt_count(state),
    do:
      state.unresolved_cleanup_count +
        if(state.prior_domain_debt, do: state.prior_domain_debt.count, else: 0)

  defp register_observer({:subscribe, pid}, _from, state)
       when is_pid(pid) and node(pid) == node() do
    existing = Enum.find(state.subscribers, fn {_token, {owner, _}} -> owner == pid end)

    cond do
      not Process.alive?(pid) ->
        {:reply, {:error, Error.new(:invalid_subscriber)}, state}

      existing != nil ->
        {token, _} = existing
        {:reply, {:ok, token, self(), description(state, true)}, state}

      map_size(state.subscribers) >= 64 ->
        {:reply, {:error, Error.new(:observer_limit)}, state}

      true ->
        token = make_ref()

        {:reply, {:ok, token, self(), description(state, true)},
         %{state | subscribers: Map.put(state.subscribers, token, {pid, Process.monitor(pid)})}}
    end
  end

  defp register_observer(_, _, state),
    do: {:reply, {:error, Error.new(:invalid_subscriber)}, state}

  defp busy?(state),
    do:
      state.preparation != nil or state.active != nil or
        state.retiring_active != nil or state.publication != nil or state.cleanup != []

  defp admission_status(state, structural) do
    case state.eligibility do
      :ready ->
        if(
          not structural and
            busy?(state),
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
      trace: %Trace{
        trace_id: id(),
        span_id: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      },
      operation: Keyword.fetch!(warmup, :operation),
      requirements: Keyword.get(warmup, :requirements),
      budget_ms: Keyword.get(warmup, :budget_ms, 30_000)
    }

    deadline = now() + request.budget_ms

    with :ok <- Request.ingress(request),
         true <- request.budget_ms <= state.max_budget_ms,
         false <- match?(%Operation{namespace: "snakepit.resource"}, request.operation),
         :ok <- Requirements.satisfied?(request.requirements, description(state)) do
      {:noreply, begin_preparation(request, :warmup, :warmup, self(), nil, deadline, state)}
    else
      _ -> {:noreply, publish(%{state | eligibility: :warmup_failed})}
    end
  end

  def handle_continue(:warmup, state), do: {:noreply, state}

  defp tasks(opts) do
    case Keyword.get(opts, :task_supervisor) do
      nil ->
        case Task.Supervisor.start_link(max_children: 7) do
          {:ok, pid} -> {:ok, pid, true}
          error -> error
        end

      supervisor ->
        {:ok, supervisor, false}
    end
  end

  defp validate_hello(
         %{worker_id: worker_id, incarnation_id: incarnation, capabilities: capabilities} = hello,
         %{worker_id: worker_id, authority_id: authority_id, authority_epoch: authority_epoch}
       ) do
    selected_epoch = Map.get(hello, :authority_epoch, authority_epoch)

    fence_valid =
      is_nil(hello[:fence]) or
        (Snakepit.Core.GuestMessage.fence?(hello[:fence]) and
           hello.fence["worker_id"] == worker_id and hello.fence["incarnation_id"] == incarnation and
           hello.fence["session_id"] == hello[:session_id] and
           hello.fence["authority_id"] == authority_id and
           hello.fence["authority_epoch"] == selected_epoch)

    original_valid =
      is_nil(hello[:original_identity]) or
        (is_map(hello.original_identity) and
           Value.validate(hello.original_identity, max_depth: 8, max_items: 128, max_bytes: 4096) ==
             :ok)

    if Contract.id?(incarnation) and Contract.id?(selected_epoch) and is_map(capabilities) and
         fence_valid and original_valid,
       do: Value.validate(capabilities),
       else: {:error, Error.new(:invalid_peer, "Peer identity or capabilities are invalid")}
  end

  defp validate_hello(_, _),
    do: {:error, Error.new(:wrong_worker, "Handshake did not identify the configured worker")}

  defp start_connection(state, options, from, end_at, kind) do
    owner = self()
    token = make_ref()
    binding = state.binding
    identity = state.identity
    ownership = state.ownership
    generation = state.connection_generation
    catalog = state.catalog
    permit = :atomics.new(1, signed: false)
    :atomics.put(permit, 1, 1)
    open? = fn -> :atomics.get(permit, 1) == 1 and now() < end_at and Process.alive?(owner) end

    task =
      Task.Supervisor.async_nolink(state.tasks, fn ->
        with :ok <- prepare_binding(binding, options, catalog, open?), true <- open?.() do
          connect(binding, options, identity, ownership, owner, end_at, token, open?, generation)
        else
          _ -> {:error, Error.new(:invalid_config)}
        end
      end)

    timer = Process.send_after(self(), {:connect_deadline, task.ref}, max(0, end_at - now()))

    %{
      state
      | connection_task: %{
          task: task,
          token: token,
          timer: timer,
          from: from,
          deadline: end_at,
          options: options,
          identity: identity,
          result: nil,
          connection: nil,
          expired: false,
          kind: kind,
          permit: permit
        }
    }
  end

  defp prepare_binding(binding, options, catalog, open?) do
    with true <- open?.() and Code.ensure_loaded?(binding),
         true <-
           function_exported?(binding, :connect, 1) and function_exported?(binding, :execute, 2) and
             function_exported?(binding, :disconnect, 1),
         true <- open?.(),
         true <-
           not function_exported?(binding, :validate_options, 1) or
             match?({:ok, _}, binding.validate_options(options)),
         true <- open?.(),
         true <-
           is_nil(catalog) or
             Enum.all?(catalog.entries, fn {_, definition} ->
               open?.() and Code.ensure_loaded?(definition.adapter) and
                 function_exported?(definition.adapter, :lower, 3) and
                 function_exported?(definition.adapter, :validate_result, 2)
             end),
         true <- open?.() do
      :ok
    else
      _ -> {:error, Error.new(:invalid_config)}
    end
  rescue
    _ -> {:error, Error.new(:invalid_config)}
  catch
    _, _ -> {:error, Error.new(:invalid_config)}
  end

  defp connect(binding, options, identity, ownership, recipient, end_at, token, open?, generation) do
    result =
      case ownership do
        :attached ->
          if binding == Snakepit.Binding.Guest,
            do: binding.connect_for(options, recipient, end_at, generation),
            else: binding.connect(options)

        {:owned, custodian} ->
          with true <-
                 Code.ensure_loaded?(binding) and function_exported?(binding, :connect_owned, 2),
               {:ok, secret} <- Custodian.launch_proof(custodian),
               true <- open?.() do
            binding.connect_owned(options, secret)
          else
            _ -> {:error, Error.new(:owned_peer_unverified)}
          end
      end

    case result do
      {:ok, connection, hello} ->
        # Reserve first, register the concrete connection in the Endpoint, then
        # validate/attach or dispose. A callback crash cannot erase this identity.
        monitor = Process.monitor(recipient)
        send(recipient, {:connection_reserved, token, self(), connection})

        admitted =
          receive do
            {:connection_registered, ^token, valid} -> valid
            {:DOWN, ^monitor, :process, ^recipient, _} -> false
          after
            max(0, end_at - now()) -> false
          end

        Process.demonitor(monitor, [:flush])

        valid =
          with true <- admitted and now() < end_at,
               :ok <- validate_hello(hello, identity),
               true <- ownership == :attached or Map.get(hello, :launch_verified) == true,
               do: :ok

        case valid do
          :ok ->
            {:ok, connection, hello}

          _ ->
            verdict = disconnect_call(binding, connection, :abandon)
            {:rejected, Error.new(:peer_unverified), connection, verdict}
        end

      {:error, %Error{}} = error ->
        error

      _ ->
        {:uncertain, Error.new(:connection_failed)}
    end
  rescue
    # An acquired-but-unobserved callback is uncertainty, never proof that no
    # connection exists. Retain the original task/domain charge without Task's
    # default inspection of credential-bearing binding options.
    _ -> {:uncertain, Error.new(:connection_failed)}
  catch
    _, _ -> {:uncertain, Error.new(:connection_failed)}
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
    if Authority.confirm?(
         now(),
         entry.deadline,
         state.transport_state == :connected and state.session_id == entry.session_id,
         Process.alive?(owner)
       ) do
      {:reply, :ok, state |> clear_publication() |> maybe_cleanup() |> advance_drain()}
    else
      {:reply, {:error, Error.new(:resource_delivery_unknown)},
       quarantine(state, entry.outcome, :resource_delivery_unknown)}
    end
  end

  def handle_call({:confirm_publication, _}, _from, state),
    do: {:reply, {:error, Error.new(:stale_publication)}, state}

  def handle_call({:startup, deadline}, from, %{startup: %{deadline: deadline} = startup} = state) do
    cond do
      startup.result != nil -> {:reply, startup.result, state}
      startup.waiter != nil -> {:reply, {:error, Error.new(:connection_pending)}, state}
      now() >= deadline -> {:reply, {:error, Error.new(:connection_expired)}, state}
      true -> {:noreply, %{state | startup: %{startup | waiter: from}}}
    end
  end

  def handle_call({:startup, _}, _, state),
    do: {:reply, {:error, Error.new(:invalid_request)}, state}

  def handle_call(:describe, _from, state), do: {:reply, {:ok, description(state)}, state}

  def handle_call({:subscribe, _}, _from, state),
    do: {:reply, {:error, Error.new(:bounded_observer_inlet_required)}, state}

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
            drain: %{policy: policy, timer: timer, token: token, deadline: now() + timeout}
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
       startup: %{
         deadline: state.startup.deadline,
         expired: state.startup.expired,
         settled: state.startup.result != nil
       },
       unresolved_cleanup_count: debt_count(state),
       diagnostics: Observation.snapshot(state.telemetry_sink),
       pending_effects: %{
         connect: if(state.connection_task, do: 1, else: 0),
         disconnect: map_size(state.disconnects),
         close: if(state.control_close, do: 1, else: 0),
         preparation: if(state.preparation, do: 1, else: 0),
         retiring_invocation: if(state.retiring_active, do: 1, else: 0),
         reconciliation: if(state.cleanup_reconciliation, do: 1, else: 0)
       }
     }, state}
  end

  def handle_call(:reconnect, _from, %{ownership: {:owned, _}} = state),
    do:
      {:reply,
       {:error,
        Error.new(
          :owned_restart_required,
          "Restart the owned supervision pair so its lifecycle claim is renewed"
        )}, state}

  def handle_call(:reconnect, _from, %{prior_domain_debt: debt} = state) when not is_nil(debt),
    do:
      {:reply,
       {:error,
        Error.new(
          :prior_domain_unresolved,
          "The current domain and one prior unresolved domain exhaust this Endpoint's physical budget"
        )}, state}

  def handle_call(:reconnect, _from, %{control_close: close} = state) when not is_nil(close),
    do: {:reply, {:error, Error.new(:cleanup_pending)}, state}

  def handle_call(:reconnect, _from, %{connection_task: task} = state) when not is_nil(task),
    do: {:reply, {:error, Error.new(:connection_pending)}, state}

  def handle_call(:reconnect, _from, %{disconnects: tasks} = state) when map_size(tasks) > 1,
    do: {:reply, {:error, Error.new(:cleanup_pending)}, state}

  def handle_call(:reconnect, _from, %{publication: publication} = state)
      when not is_nil(publication),
      do: {:reply, {:error, Error.new(:busy)}, state}

  def handle_call(:reconnect, _from, %{active: active} = state) when not is_nil(active),
    do: {:reply, {:error, Error.new(:busy)}, state}

  def handle_call(:reconnect, _from, %{retiring_active: task} = state) when not is_nil(task),
    do: {:reply, {:error, Error.new(:cleanup_pending)}, state}

  def handle_call(:reconnect, _from, %{preparation: preparation} = state)
      when not is_nil(preparation),
      do: {:reply, {:error, Error.new(:busy)}, state}

  def handle_call(:reconnect, _from, %{transport_state: :connected} = state),
    do: {:reply, {:error, Error.new(:drain_required)}, state}

  def handle_call(:reconnect, from, state) do
    cond do
      Enum.any?(state.disconnects, fn {_, entry} -> entry.connection !== state.connection end) ->
        {:reply, {:error, Error.new(:cleanup_pending)}, state}

      map_size(state.scopes) > 0 ->
        {:reply, {:error, Error.new(:live_scopes, "Close scopes before reconnecting")}, state}

      true ->
        options =
          if state.binding == Snakepit.Binding.Guest,
            do: Map.put(state.binding_options, :authority_epoch, id()),
            else: state.binding_options

        {:noreply,
         start_connection(state, options, from, now() + state.connect_timeout_ms, :reconnect)}
    end
  end

  defp reconnect_peer(state, connection, hello) do
    case validate_hello(hello, state.identity) do
      :ok ->
        replace_connection(state, connection, hello)

      {:error, error} ->
        {:reply, {:error, error}, disconnect_async(state, connection)}
    end
  end

  defp replace_connection(state, connection, hello) do
    if state.eligibility in [:quarantined, :unavailable] and
         hello.incarnation_id == state.identity.incarnation_id do
      state = disconnect_async(state, connection)

      {:reply,
       {:error,
        Error.new(
          :quiescence_unproven,
          "The same incarnation may still be executing; reconnect cannot establish safe reuse"
        )}, state}
    else
      install_connection(state, connection, hello)
    end
  end

  defp install_connection(state, connection, hello) do
    debt =
      if hello.incarnation_id != state.identity.incarnation_id and
           (state.unresolved_cleanup_count > 0 or
              state.eligibility in [:quarantined, :unavailable]) do
        %{
          identity: state.identity,
          fence: state.application_fence,
          session_id: state.session_id,
          binding_ref: state.binding_ref,
          connection: state.connection,
          binding: state.binding,
          original_provider_evidence: state.original_provider_evidence,
          ownership: state.ownership,
          release_predicate:
            if(state.ownership == :attached,
              do: :authenticated_external_reclamation,
              else: :original_native_cessation
            ),
          count: max(1, state.unresolved_cleanup_count),
          reason: state.eligibility
        }
      else
        state.prior_domain_debt
      end

    state = disconnect_async(state, state.connection)

    identity = %{
      state.identity
      | authority_epoch: Map.get(hello, :authority_epoch, state.identity.authority_epoch),
        incarnation_id: hello.incarnation_id
    }

    if state.binding_monitor, do: Process.demonitor(state.binding_monitor, [:flush])

    next = %{
      state
      | connection: connection,
        prior_domain_debt: debt,
        capabilities: hello.capabilities,
        identity: identity,
        application_fence: application_fence(hello, identity),
        original_provider_evidence: Map.get(hello, :original_identity),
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

  defp admit(
         {:invoke, %{operation: %Operation{namespace: "snakepit.resource"}} = request, _, _},
         _,
         state
       ),
       do: {:reply, Outcome.rejected(request, :reserved_operation), state}

  defp admit({{:open_scope, owner_id}, request, owner, submitted}, from, state) do
    if map_size(state.scopes) >= state.max_scopes do
      {:reply, {:error, Error.new(:scope_limit)}, state}
    else
      scope =
        struct!(
          Scope,
          Map.merge(
            ResourceDomain.identity(state.identity),
            %{id: id(), owner_id: owner_id, generation: 0}
          )
        )

      request = put_in(request.operation.payload, %{"scope" => Scope.to_map(scope)})
      admit_valid(request, owner, submitted, from, {:open_scope, scope}, state)
    end
  end

  defp admit({action, request, owner, submitted}, from, state)
       when action in [:invoke, :close_scope, :release],
       do: admit_valid(request, owner, submitted, from, action, state)

  defp available(state, request, action) do
    cond do
      draining?(state, request, action) ->
        {:error, Error.new(:draining)}

      state.eligibility == :quarantined ->
        {:error, Error.new(:quarantined)}

      state.eligibility not in [:ready, :draining] ->
        {:error, Error.new(:target_unavailable)}

      state.transport_state != :connected ->
        {:error, Error.new(:session_lost)}

      busy?(state) ->
        {:error, Error.new(:busy)}

      true ->
        :ok
    end
  end

  defp draining?(state, request, action) do
    state.eligibility == :draining and
      (is_nil(request.scope) or (state.drain.policy != :wait and action == :invoke))
  end

  defp caller_budget(owner, request, state) do
    cond do
      not is_pid(owner) or not Process.alive?(owner) -> {:error, Error.new(:caller_down)}
      request.budget_ms <= 0 -> {:error, Error.new(:deadline_exceeded)}
      request.budget_ms > state.max_budget_ms -> {:error, Error.new(:budget_limit)}
      true -> :ok
    end
  end

  defp admit_valid(request, owner, submitted, from, action, state) do
    deadline = submitted + request.budget_ms
    request = %{request | budget_ms: request.budget_ms - max(0, now() - submitted)}

    requirements = if action in [:close_scope, :release], do: nil, else: request.requirements

    result =
      with :ok <- available(state, request, action),
           :ok <- caller_budget(owner, request, state),
           :ok <- Requirements.satisfied?(requirements, description(state)),
           do: :ok

    case result do
      :ok ->
        {:noreply,
         begin_preparation(request, action, owner, elem(from, 0), from, deadline, state)}

      {:error, error} ->
        outcome = Outcome.rejected(request, error)
        {:reply, public_result(action, outcome), state}
    end
  end

  defp begin_preparation(request, action, owner, sender, from, deadline, state) do
    snapshot = state

    task =
      Task.Supervisor.async_nolink(state.tasks, fn ->
        # Principal resolution, lowering and trusted policy execute outside the
        # control owner. Arbitrary callback return terms stay inside this task.
        case decide(request, action, owner, sender, deadline, snapshot) do
          {:ok, %Admitted{} = decision} ->
            {:ok, decision}

          {:error, %Error{} = error} ->
            if Outcome.valid_for?(Outcome.rejected(request, error), request),
              do: {:error, error},
              else: {:error, Error.new(:admission_denied)}
        end
      end)

    timer =
      Process.send_after(self(), {:preparation_deadline, task.ref}, max(0, deadline - now()))

    monitor = if is_pid(owner), do: Process.monitor(owner)

    %{
      state
      | preparation: %{
          task: task,
          timer: timer,
          owner_monitor: monitor,
          request: request,
          action: action,
          owner: owner,
          from: from,
          deadline: deadline,
          fence: Requirements.fence(description(state)),
          catalog: state.catalog,
          policy: state.admission_policy,
          resolver: state.principal_resolver,
          result: nil,
          expired: false
        }
    }
  end

  defp finish_preparation(state, entry, reason) do
    Process.cancel_timer(entry.timer)
    if entry.owner_monitor, do: Process.demonitor(entry.owner_monitor, [:flush])
    next = %{state | preparation: nil}

    decision =
      case entry.result do
        {:ok, %Admitted{} = admitted} when reason == :normal -> admitted
        _ -> nil
      end

    allowed =
      not entry.expired and decision != nil and
        entry.catalog === state.catalog and entry.policy === state.admission_policy and
        entry.resolver === state.principal_resolver and
        entry.fence === Requirements.fence(description(state))

    if allowed and recheck_preparation(decision, entry.owner, next) == :ok do
      dispatch(decision, if(entry.owner == :warmup, do: nil, else: entry.owner), entry.from, next)
    else
      if entry.from do
        error =
          case entry.result do
            {:error, %Error{} = error} when reason == :normal -> error
            _ -> Error.new(:admission_denied)
          end

        GenServer.reply(
          entry.from,
          public_result(entry.action, Outcome.rejected(entry.request, error))
        )
      end

      next = if entry.action == :warmup, do: %{next | eligibility: :warmup_failed}, else: next
      next |> publish() |> maybe_cleanup() |> advance_drain()
    end
  end

  defp recheck_preparation(decision, owner, state) do
    request = decision.request
    prepared = decision.prepared

    available =
      if decision.action == :warmup do
        if state.eligibility == :warming and state.transport_state == :connected,
          do: :ok,
          else: {:error, Error.new(:unavailable)}
      else
        available(state, request, decision.action)
      end

    with :ok <- available,
         true <- decision.fence === Requirements.fence(description(state)),
         :ok <- authorize_scope(request.scope, owner, state),
         :ok <- same_principal(request.scope, decision.principal, state),
         true <-
           not match?({:open_scope, _}, decision.action) or
             map_size(state.scopes) < state.max_scopes,
         :ok <- capability_allowed?(prepared.operation, state) do
      selection = %{
        authority: decision.fence,
        access: Admission.access(decision.principal, prepared),
        deadline: decision.deadline,
        caller_alive: owner == :warmup or (is_pid(owner) and Process.alive?(owner)),
        lane_reserved: true,
        resources_authorized: true,
        session_live: state.transport_state == :connected,
        profile: state.admission_mode
      }

      evidence = %Admission.Evidence{
        authority: decision.fence,
        deployment_id: prepared.deployment_id || state.identity.authority_id,
        bindings: if(state.catalog, do: Catalog.bindings(state.catalog), else: %{}),
        isolation: :external,
        capabilities: state.capabilities,
        labels: state.labels,
        profile: state.profile
      }

      Admission.final(request, selection, evidence, :ok, now())
    else
      _ -> {:error, Error.new(:admission_denied)}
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
         {:ok, subject} <-
           if(cleanup,
             do: cleanup_subject(request.scope, state),
             else: principal(state, %{sender: sender, owner: owner})
           ),
         :ok <- same_principal(request.scope, subject, state),
         {:ok, prepared} <- Authority.prepare(state.catalog, request, :attached),
         :ok <- capability_allowed?(prepared.operation, state),
         :ok <- deployment_check(request, action, subject, prepared, state),
         selection = %{
           authority: Requirements.fence(description(state)),
           access: Admission.access(subject, prepared),
           deadline: deadline,
           caller_alive:
             owner == :warmup or is_nil(owner) or (is_pid(owner) and Process.alive?(owner)),
           lane_reserved: true,
           resources_authorized: true,
           session_live: state.transport_state == :connected,
           profile: state.admission_mode
         },
         evidence = %Admission.Evidence{
           authority: selection.authority,
           deployment_id: prepared.deployment_id || state.identity.authority_id,
           bindings: if(state.catalog, do: Catalog.bindings(state.catalog), else: %{}),
           isolation: :external,
           capabilities: state.capabilities,
           labels: state.labels,
           profile: state.profile
         },
         :ok <- Admission.final(request, selection, evidence, :ok, now()) do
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
    if state.scopes[id].principal == subject,
      do: :ok,
      else: {:error, Error.new(:admission_denied)}
  end

  defp cleanup_subject(%Scope{id: id}, state), do: {:ok, state.scopes[id].principal}

  defp deployment_check(_, action, _, _, _) when action in [:close_scope, :release], do: :ok

  defp deployment_check(request, action, subject, prepared, state) do
    ordinary = action in [:invoke, :warmup]
    bound = not is_nil(prepared.definition)
    authority = Requirements.fence(description(state))
    access = Admission.access(subject, prepared)

    cond do
      bound and state.admission_mode != :contract_bound ->
        {:error, Error.new(:admission_denied)}

      ordinary and not bound and state.admission_mode == :contract_bound ->
        {:error, Error.new(:admission_denied)}

      ordinary and bound and state.admission_policy == :local_catalog ->
        Admission.local(request, authority, access, state.catalog)

      not ordinary and state.admission_mode == :constrained_service ->
        {:error, Error.new(:admission_denied)}

      true ->
        authorize_deployment(request, authority, access, state)
    end
  end

  defp authorize_deployment(request, authority, access, state) do
    with policy when is_function(policy, 3) <- state.admission_policy,
         {:ok, evidence, grant} <- policy.(request, authority, access) do
      Admission.check(request, authority, access, evidence, grant)
    else
      _ -> {:error, Error.new(:admission_denied)}
    end
  end

  defp capability_allowed?(%Operation{ref: ref}, %{
         catalog: %Catalog{} = catalog,
         capabilities: %{"capability_schema" => "snakepit.capabilities/1", "catalog_id" => pin}
       })
       when not is_nil(ref) and pin == catalog.id do
    if Map.has_key?(catalog.entries, ref),
      do: :ok,
      else: {:error, Error.new(:capability_unsupported)}
  end

  defp capability_allowed?(operation, state) do
    case state.capabilities do
      %{"capability_schema" => "snakepit.capabilities/1", "operations" => ops} when is_map(ops) ->
        if Map.get(ops, operation.namespace) == true,
          do: :ok,
          else: {:error, Error.new(:capability_unsupported)}

      _ ->
        {:error, Error.new(:capability_unsupported)}
    end
  end

  defp authorize_scope(nil, _owner, _state), do: :ok

  defp authorize_scope(%Scope{} = scope, owner, state) do
    case Map.get(state.scopes, scope.id) do
      %{scope: stored, owner: ^owner} ->
        if Scope.valid_for?(scope, ResourceDomain.identity(state.identity)) and
             same_scope?(scope, stored),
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

  defp admitted(request, action, deadline, state, prepared, principal) do
    %Admitted{
      request: request,
      action: action,
      deadline: deadline,
      prepared: prepared,
      principal: principal,
      fence: Requirements.fence(description(state))
    }
  end

  # No queue or intervening receive between final admission and this handoff.
  defp dispatch(
         %Admitted{
           request: request,
           action: action,
           deadline: deadline,
           fence: fence,
           prepared: prepared,
           principal: principal
         },
         owner,
         from,
         state
       ) do
    ^fence = Requirements.fence(description(state))
    attempt = Authority.dispatch(request)
    monitor = if is_pid(owner), do: Process.monitor(owner), else: nil
    binding = state.binding
    connection = state.connection

    task =
      Task.Supervisor.async_nolink(state.tasks, fn ->
        execute(binding, connection, request, prepared, deadline)
      end)

    timer = Process.send_after(self(), {:request_deadline, task.ref}, max(0, deadline - now()))

    %{
      state
      | active: %{
          attempt: attempt,
          principal: principal,
          definition: prepared.definition,
          task: task,
          timer: timer,
          deadline: deadline,
          owner: owner,
          owner_monitor: monitor,
          from: from,
          action: action,
          correlation: nil,
          terminal_digest: nil,
          result: nil,
          task_down: false
        }
    }
  end

  defp execute(binding, connection, request, prepared, deadline) do
    # A delayed task cannot restart the admitted time budget.
    case deadline - now() do
      remaining when remaining > 0 ->
        case binding.execute(connection, %{
               request
               | operation: prepared.operation,
                 budget_ms: min(remaining, request.budget_ms)
             }) do
          %Outcome{} = raw ->
            Authority.assess(request, prepared.definition, raw)

          other ->
            other
        end

      _ ->
        {:error, :not_dispatched, Error.new(:deadline_exceeded)}
    end
  rescue
    # Binding callbacks may contain launch credentials, key paths or application
    # payloads in their exception and arguments. Never let Task's default error
    # reporting inspect those values. Dispatch certainty remains conservative;
    # the actual Task DOWN and original domain cleanup still own retirement.
    _ -> {:error, :possibly_dispatched, Error.new(:binding_failed)}
  catch
    _, _ -> {:error, :possibly_dispatched, Error.new(:binding_failed)}
  end

  @impl true
  def handle_info({:inbox, slot, wake}, state) do
    cond do
      Inbox.owns?(state.cleanup_inbox, slot, wake) ->
        cleanup_admit(state, slot, wake)

      Inbox.owns?(state.observer_inbox, slot, wake) ->
        Inbox.accept(state.observer_inbox, slot, wake, state, &register_observer/3)

      slot == 0 ->
        Inbox.accept(state.inbox, 0, wake, state, &admit/3)

      true ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:connection_reserved, token, pid, connection},
        %{connection_task: %{token: token, task: %{pid: pid}, connection: nil} = entry} = state
      ) do
    next = %{state | connection_task: %{entry | connection: connection}}
    send(pid, {:connection_registered, token, not entry.expired and now() < entry.deadline})
    {:noreply, next}
  end

  def handle_info({ref, result}, %{connection_task: %{task: %{ref: ref}} = entry} = state),
    do: {:noreply, %{state | connection_task: %{entry | result: result}}}

  def handle_info(
        {:connect_deadline, ref},
        %{connection_task: %{task: %{ref: ref}} = entry} = state
      ) do
    :atomics.put(entry.permit, 1, 0)
    if entry.from, do: GenServer.reply(entry.from, {:error, Error.new(:connection_expired)})
    next = %{state | connection_task: %{entry | from: nil, expired: true}}

    next =
      if entry.kind == :initial do
        next = %{next | eligibility: :unavailable, startup: %{next.startup | expired: true}}

        next
        |> retire_owned(%{reason: :startup_expired})
        |> startup_result({:error, Error.new(:connection_expired)})
        |> publish()
      else
        next
      end

    {:noreply, next}
  end

  def handle_info({:connect_deadline, _}, state), do: {:noreply, state}

  def handle_info(
        {:DOWN, ref, :process, pid, reason},
        %{connection_task: %{task: %{ref: ref, pid: pid}} = entry} = state
      ) do
    Process.cancel_timer(entry.timer)
    next = %{state | connection_task: nil}

    case entry.result do
      {:ok, connection, hello} when reason == :normal ->
        if candidate_valid?(state, entry) do
          begin_attachment(next, entry, connection, hello)
        else
          next = disconnect_async(next, connection)
          {:noreply, connection_failed(next, entry, Error.new(:connection_expired))}
        end

      {:rejected, %Error{} = error, connection, verdict} when reason == :normal ->
        next =
          if verdict == :ok,
            do: next,
            else: retain_disconnect(next, connection, entry, :disposal_failed)

        {:noreply, connection_failed(next, entry, error)}

      {:error, %Error{} = error} when reason == :normal and is_nil(entry.connection) ->
        {:noreply, connection_failed(next, entry, error)}

      _ ->
        # Task DOWN releases only its execution slot. A registered connection
        # or unknown acquisition remains charged and forbids another connect.
        next =
          if is_nil(entry.connection),
            do: %{next | connection_task: %{entry | task: nil, from: nil, result: :unresolved}},
            else: retain_disconnect(next, entry.connection, entry, :connection_owner_failed)

        {:noreply, connection_failed(next, entry, Error.new(:connection_failed))}
    end
  end

  def handle_info(
        {[:alias | ref], answer},
        %{connection_task: %{attach: %{ref: ref}} = entry} = state
      ) do
    Process.demonitor(ref, [:flush])
    Process.cancel_timer(entry.timer)
    {:ok, connection, hello} = entry.result
    next = %{state | connection_task: nil}

    if answer == :ok and candidate_valid?(state, entry) do
      install_candidate(next, entry, connection, hello)
    else
      {:noreply,
       next
       |> disconnect_async(connection)
       |> connection_failed(entry, Error.new(:owned_peer_unverified))}
    end
  end

  def handle_info(
        {:connect_attachment_deadline, ref},
        %{connection_task: %{attach: %{ref: ref}} = entry} = state
      ) do
    # This request has no disposable local task. Lifecycle retains its original
    # inspection worker; candidate disposal and native retirement stay charged.
    Process.demonitor(ref, [:flush])
    {:ok, connection, _} = entry.result

    {:noreply,
     %{state | connection_task: nil}
     |> disconnect_async(connection)
     |> connection_failed(%{entry | expired: true}, Error.new(:connection_expired))}
  end

  def handle_info(
        {:DOWN, ref, :process, _, _},
        %{connection_task: %{attach: %{ref: ref}} = entry} = state
      ) do
    Process.cancel_timer(entry.timer)
    {:ok, connection, _} = entry.result

    {:noreply,
     %{state | connection_task: nil}
     |> disconnect_async(connection)
     |> connection_failed(entry, Error.new(:custodian_unavailable))}
  end

  def handle_info({:disconnect_deadline, ref}, state) do
    case state.disconnects[ref] do
      nil -> {:noreply, state}
      entry -> {:noreply, put_in(state.disconnects[ref], %{entry | expired: true})}
    end
  end

  def handle_info({ref, result}, %{preparation: %{task: %{ref: ref}} = entry} = state),
    do: {:noreply, %{state | preparation: %{entry | result: result}}}

  def handle_info(
        {:preparation_deadline, ref},
        %{preparation: %{task: %{ref: ref}} = entry} = state
      ) do
    if entry.from,
      do:
        GenServer.reply(
          entry.from,
          public_result(entry.action, Outcome.rejected(entry.request, :deadline_exceeded))
        )

    next = %{state | preparation: %{entry | from: nil, expired: true}}

    next =
      if entry.action == :warmup, do: publish(%{next | eligibility: :warmup_failed}), else: next

    {:noreply, next}
  end

  def handle_info({:preparation_deadline, _}, state), do: {:noreply, state}

  def handle_info(
        {:DOWN, ref, :process, _, _},
        %{preparation: %{owner_monitor: ref} = entry} = state
      ),
      do: {:noreply, %{state | preparation: %{entry | from: nil, expired: true}}}

  def handle_info(
        {:DOWN, ref, :process, _, reason},
        %{preparation: %{task: %{ref: ref}} = entry} = state
      ),
      do: {:noreply, finish_preparation(state, entry, reason)}

  def handle_info({ref, result}, %{cleanup_reconciliation: %{task: %{ref: ref}} = entry} = state) do
    # Keep the finite observed result until this exact task's DOWN. A callback
    # receipt is not a permission to kill or replace a still-owned worker.
    verdict =
      if result == :complete and entry.verdict in [:pending, :complete],
        do: :complete,
        else: :insufficient

    {:noreply, %{state | cleanup_reconciliation: %{entry | verdict: verdict}}}
  end

  def handle_info(
        {:cleanup_verification_deadline, ref},
        %{cleanup_reconciliation: %{task: %{ref: ref}} = entry} = state
      ) do
    if entry.from, do: GenServer.reply(entry.from, {:error, Error.new(:cleanup_unconfirmed)})
    # The task, native calls, files and evidence remain owned. No next verifier
    # can occupy this inlet until this exact task returns or actually terminates.
    {:noreply, %{state | cleanup_reconciliation: %{entry | from: nil, expired: true}}}
  end

  def handle_info({:cleanup_verification_deadline, _}, state), do: {:noreply, state}

  def handle_info(
        {:DOWN, ref, :process, _, _},
        %{cleanup_reconciliation: %{monitor: ref} = entry} = state
      ),
      do: {:noreply, %{state | cleanup_reconciliation: %{entry | from: nil}}}

  def handle_info(
        {:DOWN, ref, :process, _, reason},
        %{cleanup_reconciliation: %{task: %{ref: ref}} = entry} = state
      ) do
    Process.cancel_timer(entry.timer)
    Process.demonitor(entry.monitor, [:flush])

    sufficient =
      reason == :normal and entry.verdict == :complete and
        state.prior_domain_debt === entry.domain

    sufficient =
      sufficient and
        Connections.reconciled(state.connection_generation, entry.domain.connection) == :ok

    next = if sufficient, do: %{state | prior_domain_debt: nil}, else: state
    answer = if sufficient, do: :ok, else: {:error, Error.new(:cleanup_unconfirmed)}
    if entry.from, do: GenServer.reply(entry.from, answer)
    {table, _} = state.cleanup_inbox
    Inbox.release(table, entry.slot)
    {:noreply, publish(%{next | cleanup_reconciliation: nil})}
  end

  def handle_info({ref, result}, %{active: %{task: %{ref: ref}}} = state) do
    event =
      case result do
        %Outcome{} = outcome ->
          if (outcome.worker == Map.take(state.identity, [:worker_id, :incarnation_id]) or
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

    {:noreply, put_in(state.active.result, event)}
  end

  def handle_info({ref, result}, %{control_close: %{task: %{ref: ref}} = close} = state),
    do: {:noreply, %{state | control_close: %{close | result: result}}}

  def handle_info(
        {:DOWN, ref, :process, _, reason},
        %{control_close: %{task: %{ref: ref}} = close} = state
      ) do
    Process.cancel_timer(close.timer)

    if reason == :normal and close.result == :ok and not close.expired and now() < close.deadline and
         close.identity == state.identity and close.connection == state.connection and
         state.eligibility == :draining and not state.custody_lost do
      state = retire_owned(state, %{reason: :drained})

      {:noreply,
       publish(%{
         state
         | control_close: nil,
           drain: nil,
           eligibility: :drained,
           transport_state: :session_lost
       })}
    else
      {:noreply, close_unresolved(state, :cleanup_unconfirmed)}
    end
  end

  def handle_info({:close_deadline, ref}, %{control_close: %{task: %{ref: ref}} = close} = state) do
    state = %{state | control_close: %{close | expired: true}}
    {:noreply, close_unresolved(state, :cleanup_unconfirmed, false)}
  end

  def handle_info({:close_deadline, _}, state), do: {:noreply, state}

  def handle_info({:snakepit_binding_delivery, ref, request_id, attempt_id, correlation}, state) do
    active = state.active
    recent = state.recent_attempt

    cond do
      ref != nil and ref == state.binding_ref and active != nil and
        active.attempt.request.request_id == request_id and
        active.attempt.request.attempt_id == attempt_id and
        valid_delivery?(correlation, state.identity, state.session_id) and
          active.correlation == nil ->
        {:noreply, put_in(state.active.correlation, correlation)}

      recent != nil and ref == recent.binding_ref and recent.request.request_id == request_id and
        recent.request.attempt_id == attempt_id and recent.correlation == nil and
          valid_delivery?(correlation, recent.identity, recent.session_id) ->
        {:noreply, put_in(state.recent_attempt.correlation, correlation)}

      true ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:snakepit_binding_terminal, ref, correlation, %Outcome{} = terminal, digest},
        state
      )
      when is_binary(digest) and byte_size(digest) == 32 do
    state =
      if state.active != nil and ref == state.binding_ref and
           state.active.correlation === correlation do
        active = state.active

        if terminal.worker == Map.take(state.identity, [:worker_id, :incarnation_id]) and
             Outcome.valid_for?(terminal, active.attempt.request) and
             valid_result_for_attempt?(terminal, active) do
          assessed = Authority.assess(active.attempt.request, active.definition, terminal)
          # The authenticated Session terminal is independent of its blocking
          # caller task's mailbox/lifetime. This exact receipt can establish
          # execution knowledge even when the original caller end has passed.
          # Cancelling the completed local waiter grants no external kill right.
          settle(put_in(state.active.terminal_digest, digest), {:reply, assessed})
        else
          settle(state, {:fail, :invalid_reply})
        end
      else
        state
      end

    recent = state.recent_attempt

    if recent != nil and ref == recent.binding_ref do
      case Snakepit.Core.Attempt.refine(recent, correlation, terminal, digest) do
        {:refined, updated, metadata} ->
          Observation.emit(state.telemetry_sink, [:snakepit, :attempt, :evidence], %{}, metadata)
          {:noreply, %{state | recent_attempt: updated}}

        {:known, updated} ->
          {:noreply, %{state | recent_attempt: updated}}

        {:fault, reason, _} ->
          {:noreply, quarantine(state, Outcome.unknown(recent.request, reason), reason)}

        _ ->
          {:noreply, state}
      end
    else
      {:noreply, state}
    end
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
    {:noreply, settle(state, state.active.result || :deadline)}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{active: %{owner_monitor: ref}} = state) do
    {:noreply, settle(state, :caller_down)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{active: %{task: %{ref: ref}}} = state) do
    event =
      if reason == :normal,
        do: state.active.result || {:fail, :binding_task_down},
        else: {:fail, :binding_task_down}

    {:noreply, settle(put_in(state.active.task_down, true), event)}
  end

  def handle_info(
        {:DOWN, ref, :process, pid, _},
        %{retiring_active: %{ref: ref, pid: pid}} = state
      ),
      do:
        {:noreply,
         %{state | retiring_active: nil} |> publish() |> maybe_cleanup() |> advance_drain()}

  def handle_info({[:alias | ref], result}, %{custody_retirement: %{ref: ref} = request} = state) do
    Process.demonitor(ref, [:flush])
    # This is only acknowledgement of the one original retirement request;
    # Lifecycle's provider owner and sufficient native evidence retain debt.
    {:noreply, %{state | custody_retirement: %{request | ref: nil, result: result}}}
  end

  def handle_info(
        {:DOWN, ref, :process, _, _},
        %{custody_retirement: %{ref: ref} = request} = state
      ),
      do: {:noreply, %{state | custody_retirement: %{request | ref: nil, result: :unresolved}}}

  def handle_info({:snakepit_custody_lost, pid}, %{ownership: {:owned, custodian}} = state) do
    if GenServer.whereis(custodian) == pid do
      close_connection_permit(state)
      state = clear_publication(state)

      state = %{
        state
        | eligibility: :quarantined,
          transport_state: :session_lost,
          custody_lost: true
      }

      state =
        if state.active do
          settle(state, {:fail, :custody_lost})
        else
          state
        end

      Enum.each(state.scopes, fn {_, entry} -> Process.demonitor(entry.monitor, [:flush]) end)
      state = disconnect_async(state, state.connection)

      {:noreply,
       publish(%{
         state
         | eligibility: :quarantined,
           transport_state: :session_lost,
           unresolved_cleanup_count:
             max(
               1,
               state.unresolved_cleanup_count + map_size(state.scopes) + length(state.cleanup)
             ),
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

  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    state =
      case state.disconnects[ref] do
        %{task: %{pid: ^pid}} = entry ->
          Process.cancel_timer(entry.timer)

          if reason == :normal and entry.result == :ok do
            # Physical local retirement only; original foreign-domain debt is
            # released solely through the sufficient-evidence reconciliation law.
            %{state | disconnects: Map.delete(state.disconnects, ref)}
          else
            put_in(state.disconnects[ref], %{entry | task: nil, result: :unresolved})
          end

        _ ->
          state
      end

    subscribers =
      Map.reject(state.subscribers, fn {_token, {_pid, monitor}} -> monitor == ref end)

    state = %{state | subscribers: subscribers}
    {expired, live} = Enum.split_with(state.scopes, fn {_id, entry} -> entry.monitor == ref end)

    cleanup =
      Enum.map(expired, fn {_id, entry} -> {entry.scope, entry.trace, entry.principal} end)

    state = %{state | scopes: Map.new(live), cleanup: state.cleanup ++ cleanup}
    {:noreply, state |> maybe_cleanup() |> advance_drain()}
  end

  def handle_info({:EXIT, pid, reason}, %{tasks: pid} = state),
    do: {:stop, {:task_supervisor_down, reason}, state}

  def handle_info({ref, verdict}, state) when is_reference(ref) do
    case state.disconnects[ref] do
      nil -> {:noreply, state}
      entry -> {:noreply, put_in(state.disconnects[ref], %{entry | result: verdict})}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  defp candidate_valid?(state, entry) do
    not entry.expired and now() < entry.deadline and entry.identity === state.identity and
      not state.custody_lost and state.prior_domain_debt == nil and
      Enum.all?(state.disconnects, fn {_, pending} -> pending.connection === state.connection end)
  end

  defp begin_attachment(%{ownership: :attached} = state, entry, connection, hello),
    do: install_candidate(state, entry, connection, hello)

  defp begin_attachment(%{ownership: {:owned, custodian}} = state, entry, connection, hello) do
    actual =
      %{
        state.identity
        | authority_epoch: Map.get(hello, :authority_epoch, state.identity.authority_epoch),
          incarnation_id: hello.incarnation_id
      }
      |> Map.put(:launch_verified, true)

    case Custodian.request(custodian, {:attach, self(), actual, entry.deadline}) do
      {:ok, request} ->
        timer =
          Process.send_after(
            self(),
            {:connect_attachment_deadline, request.ref},
            max(0, entry.deadline - now())
          )

        pending =
          entry
          |> Map.merge(%{
            task: nil,
            timer: timer,
            attach: request,
            result: {:ok, connection, hello}
          })

        {:noreply, %{state | connection_task: pending}}

      _ ->
        {:noreply,
         state
         |> disconnect_async(connection)
         |> connection_failed(entry, Error.new(:owned_peer_unverified))}
    end
  end

  defp install_candidate(state, entry, connection, hello) do
    cond do
      entry.kind == :initial and not state.startup.expired ->
        install_initial(state, connection, hello)

      entry.kind == :reconnect and is_nil(state.connection) ->
        if entry.from, do: GenServer.reply(entry.from, :ok)
        install_initial(state, connection, hello)

      entry.kind == :reconnect ->
        case reconnect_peer(%{state | binding_options: entry.options}, connection, hello) do
          {:reply, answer, installed, continuation} ->
            if entry.from, do: GenServer.reply(entry.from, answer)
            {:noreply, installed, continuation}

          {:reply, answer, rejected} ->
            if entry.from, do: GenServer.reply(entry.from, answer)
            {:noreply, rejected}
        end

      true ->
        {:noreply,
         state
         |> disconnect_async(connection)
         |> connection_failed(entry, Error.new(:connection_expired))}
    end
  end

  defp connection_failed(state, entry, error) do
    if entry.from, do: GenServer.reply(entry.from, {:error, error})

    if entry.kind == :initial do
      state = %{
        state
        | eligibility: :unavailable,
          transport_state: :session_lost,
          startup: %{state.startup | expired: state.startup.expired or now() >= entry.deadline}
      }

      state
      |> retire_owned(%{reason: :startup_failed, error: error})
      |> startup_result({:error, error})
      |> publish()
    else
      publish(state)
    end
  end

  defp valid_delivery?(
         %{call_id: call, delivery_seq: seq, fence: fence} = correlation,
         identity,
         session
       )
       when map_size(correlation) == 3 do
    Snakepit.Core.GuestMessage.nonce?(call) and is_binary(seq) and byte_size(seq) in 1..20 and
      Regex.match?(~r/\A[1-9][0-9]*\z/, seq) and
      String.to_integer(seq) <= 18_446_744_073_709_551_615 and
      Snakepit.Core.GuestMessage.fence?(fence) and fence["session_id"] == session and
      fence["worker_id"] == identity.worker_id and
      fence["incarnation_id"] == identity.incarnation_id and
      fence["authority_id"] == identity.authority_id and
      fence["authority_epoch"] == identity.authority_epoch
  end

  defp valid_delivery?(_, _, _), do: false

  defp publication_failure(active, outcome) do
    if match?({:open_scope, _}, active.action),
      do:
        {:error,
         Error.new(:scope_open_unknown, "Scope delivery was not confirmed", %{
           "request_id" => outcome.request_id,
           "attempt_id" => outcome.attempt_id,
           "trace_id" => outcome.trace.trace_id
         })},
      else: Outcome.unknown(active.attempt.request, :resource_delivery_unknown)
  end

  defp publish_result(state, active, outcome, result) do
    if state.eligibility in [:ready, :draining] and state.transport_state == :connected and
         now() < active.deadline and Process.alive?(active.owner) do
      token = make_ref()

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
        token: token,
        endpoint: self(),
        deadline: active.deadline,
        failure: publication_failure(active, outcome)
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

  defp valid_result_for_attempt?(outcome, active) do
    resource = active.action not in [:invoke, :warmup]

    nil_resource_result =
      not resource or outcome.status != :completed or outcome.error != nil or
        is_nil(outcome.value)

    nil_resource_result
  end

  defp settle(state, event) do
    active = state.active
    outcome = Authority.resolve(active.attempt, event, state.identity, now(), active.deadline)
    Process.cancel_timer(active.timer)
    if active.owner_monitor, do: Process.demonitor(active.owner_monitor, [:flush])

    recent =
      Snakepit.Core.Attempt.evidence(
        active.attempt.request,
        active.definition,
        active.correlation,
        outcome,
        if(outcome.status == :completed, do: active.terminal_digest)
      )
      |> Map.merge(%{
        binding_ref: state.binding_ref,
        identity: state.identity,
        session_id: state.session_id
      })

    state = %{
      state
      | active: nil,
        recent_attempt: recent,
        retiring_active: if(active.task_down, do: nil, else: active.task)
    }

    state =
      if state.eligibility == :quarantined and match?({:open_scope, _}, active.action),
        do: %{state | unresolved_cleanup_count: state.unresolved_cleanup_count + 1},
        else: apply_resource_result(active, outcome, state)

    cleanup_failed =
      cleanup_failed?(active, outcome)

    state =
      if active.action == :cleanup and (outcome.status != :completed or outcome.error != nil) do
        # Ownerless cleanup remains an obligation, not a usable scope.
        %{state | unresolved_cleanup_count: state.unresolved_cleanup_count + 1}
      else
        state
      end

    state =
      settle_state(state, active, outcome, cleanup_failed)

    Observation.emit(state.telemetry_sink, [:snakepit, :endpoint, :settlement], %{}, %{
      request_id: outcome.request_id,
      attempt_id: outcome.attempt_id,
      status: outcome.status
    })

    state =
      deliver(state, active, outcome)

    state |> maybe_cleanup() |> advance_drain()
  end

  defp settle_state(state, active, outcome, cleanup_failed) do
    cond do
      outcome.status == :unknown or outcome.resource_safety == :quarantine or cleanup_failed ->
        quarantine(state, outcome)

      session_lost?(state, outcome) ->
        lose_binding(state)

      active.action == :cleanup and outcome.status == :rejected ->
        quarantine(state, outcome)

      active.action == :warmup ->
        warmup_result(state, outcome)

      true ->
        state
    end
  end

  defp session_lost?(state, outcome) do
    state.transport_state != :connected or
      (outcome.status == :rejected and outcome.error.code in [:session_lost, "session_lost"])
  end

  defp warmup_result(state, outcome) do
    publish(%{
      state
      | eligibility:
          if(outcome.status == :completed and is_nil(outcome.error),
            do: :ready,
            else: :warmup_failed
          )
    })
  end

  defp deliver(state, active, outcome) do
    if active.from do
      result = public_result(active.action, outcome)

      if Authority.publication?(active.action, outcome) do
        publish_result(state, active, outcome, result)
      else
        GenServer.reply(active.from, result)
        state
      end
    else
      state
    end
  end

  defp cleanup_failed?(active, outcome) do
    (active.action in [:close_scope, :cleanup] and
       (outcome.status == :unknown or (outcome.status == :completed and outcome.error != nil))) or
      (outcome.status == :completed and outcome.error != nil and is_map(outcome.error.details) and
         outcome.error.details["cleanup_status"] == "failed")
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

  defp retire_owned(
         %{ownership: {:owned, custodian}, custody_lost: false, custody_retirement: nil} = state,
         reason
       ) do
    request =
      case Custodian.request(custodian, {:retire, reason}) do
        {:ok, request} -> Map.put(request, :result, :pending)
        _ -> %{pid: nil, ref: nil, result: :unresolved}
      end

    %{state | custody_retirement: request}
  end

  defp retire_owned(state, _), do: state

  defp quarantine(state, outcome, delivery_reason \\ nil) do
    state = clear_publication(state)
    Enum.each(state.scopes, fn {_id, entry} -> Process.demonitor(entry.monitor, [:flush]) end)
    state = disconnect_async(state, state.connection)

    state =
      retire_owned(state, %{
        error: if(delivery_reason, do: Error.new(delivery_reason), else: outcome.error),
        trace: outcome.trace,
        request_id: outcome.request_id,
        attempt_id: outcome.attempt_id
      })

    publish(%{
      state
      | eligibility: :quarantined,
        transport_state: :session_lost,
        unresolved_cleanup_count:
          max(1, state.unresolved_cleanup_count + map_size(state.scopes) + length(state.cleanup)),
        scopes: %{},
        cleanup: []
    })
  end

  # The close task owns the original typed cleanup result. A connection monitor
  # may observe its normal exit before that result crosses the task mailbox.
  # Keep the bounded wait; only its receipt or original deadline resolves it.
  defp lose_binding(%{control_close: close} = state) when not is_nil(close), do: state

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
    state = disconnect_async(state, state.connection)

    state = retire_owned(state, %{error: Error.new(:session_lost)})

    publish(%{
      state
      | eligibility: :unavailable,
        transport_state: :session_lost,
        unresolved_cleanup_count:
          max(1, state.unresolved_cleanup_count + map_size(state.scopes) + length(state.cleanup)),
        scopes: %{},
        cleanup: []
    })
  end

  defp advance_drain(%{preparation: preparation} = state) when not is_nil(preparation), do: state
  defp advance_drain(%{retiring_active: task} = state) when not is_nil(task), do: state
  defp advance_drain(%{control_close: close} = state) when not is_nil(close), do: state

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
            cleanup: state.cleanup ++ Enum.map(entries, &{&1.scope, &1.trace, &1.principal})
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
      binding = state.binding
      connection = state.connection
      end_at = min(state.drain.deadline, now() + 8000)

      task =
        Task.Supervisor.async_nolink(state.tasks, fn ->
          disconnect_call(binding, connection, :close)
        end)

      timer = Process.send_after(self(), {:close_deadline, task.ref}, max(0, end_at - now()))

      publish(%{
        state
        | control_close: %{
            task: task,
            timer: timer,
            deadline: end_at,
            identity: state.identity,
            connection: connection,
            result: nil,
            expired: false
          },
          transport_state: :closing
      })
    else
      lose_binding(%{state | drain: nil})
    end
  end

  defp close_unresolved(state, reason, task_retired \\ true) do
    if state.control_close, do: Process.cancel_timer(state.control_close.timer)
    if state.drain, do: Process.cancel_timer(state.drain.timer)

    publish(%{
      state
      | control_close: if(task_retired, do: nil, else: state.control_close),
        drain: nil,
        eligibility: :quarantined,
        transport_state: :session_lost,
        unresolved_cleanup_count: max(1, state.unresolved_cleanup_count)
    })
    |> then(fn next ->
      Observation.emit(next.telemetry_sink, [:snakepit, :endpoint, :cleanup], %{}, %{
        reason: reason
      })

      next
    end)
  end

  defp maybe_cleanup(
         %{
           active: nil,
           preparation: nil,
           retiring_active: nil,
           publication: nil,
           eligibility: eligibility,
           transport_state: :connected,
           cleanup: [{scope, trace, principal} | remaining]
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

    # Only this original owner-loss queue can authorize ownerless cleanup. Its
    # original principal is retained; revocation never invents a new caller or
    # releases the obligation. The same pure final law precedes the effect.
    deadline = now() + request.budget_ms
    prepared = %Catalog.Prepared{operation: request.operation}
    authority = Requirements.fence(description(state))

    evidence = %Admission.Evidence{
      authority: authority,
      deployment_id: state.identity.authority_id,
      bindings: %{},
      isolation: :external,
      capabilities: state.capabilities,
      labels: state.labels,
      profile: state.profile
    }

    selection = %{
      authority: authority,
      access: Admission.access(principal, prepared),
      deadline: deadline,
      caller_alive: true,
      lane_reserved: true,
      resources_authorized: Scope.valid_for?(scope, ResourceDomain.identity(state.identity)),
      session_live: state.transport_state == :connected,
      profile: state.admission_mode
    }

    case Admission.final(request, selection, evidence, :ok, now()) do
      :ok ->
        dispatch(admitted(request, :cleanup, deadline, state, prepared, principal), nil, nil, %{
          state
          | cleanup: remaining
        })

      {:error, error} ->
        quarantine(state, Outcome.unknown(request, error))
    end
  end

  defp maybe_cleanup(state), do: state

  defp disconnect_async(state, connection, mode \\ :abandon)
  defp disconnect_async(state, nil, _), do: state

  defp disconnect_async(state, connection, mode) do
    cond do
      Enum.any?(state.disconnects, fn {_, entry} -> entry.connection === connection end) ->
        state

      map_size(state.disconnects) >= 2 ->
        # Admission reserves current + one candidate before connect. This branch
        # cannot allocate a third disposal worker; retain the original candidate
        # reservation on an invariant violation and close further admission.
        entry = %{
          task: nil,
          token: make_ref(),
          timer: nil,
          from: nil,
          deadline: now(),
          options: state.binding_options,
          identity: state.identity,
          result: :unresolved,
          connection: connection,
          expired: true,
          kind: :blocked
        }

        %{
          state
          | connection_task: state.connection_task || entry,
            eligibility: :quarantined,
            unresolved_cleanup_count: max(1, state.unresolved_cleanup_count)
        }

      true ->
        binding = state.binding
        end_at = now() + 8000

        task =
          Task.Supervisor.async_nolink(state.tasks, fn ->
            disconnect_call(binding, connection, mode)
          end)

        timer =
          Process.send_after(self(), {:disconnect_deadline, task.ref}, max(0, end_at - now()))

        entry = %{
          task: task,
          timer: timer,
          deadline: end_at,
          connection: connection,
          identity: state.identity,
          result: nil,
          expired: false
        }

        %{state | disconnects: Map.put(state.disconnects, task.ref, entry)}
    end
  end

  defp retain_disconnect(state, connection, original, reason) do
    if Enum.any?(state.disconnects, fn {_, entry} -> entry.connection === connection end) do
      state
    else
      entry = %{
        task: nil,
        timer: nil,
        deadline: original.deadline,
        connection: connection,
        identity: original.identity,
        result: :unresolved,
        expired: original.expired,
        reason: reason
      }

      if map_size(state.disconnects) < 2 do
        %{state | disconnects: Map.put(state.disconnects, make_ref(), entry)}
      else
        %{state | connection_task: %{original | task: nil, from: nil, result: :unresolved}}
      end
    end
  end

  defp disconnect_call(binding, connection, mode) do
    monitor =
      if binding == Snakepit.Binding.Guest and is_pid(connection), do: Process.monitor(connection)

    result =
      try do
        if mode == :abandon and function_exported?(binding, :abandon, 1),
          do: binding.abandon(connection),
          else: binding.disconnect(connection)
      rescue
        _ -> :unresolved
      catch
        _, _ -> :unresolved
      end

    if monitor do
      receive do
        {:DOWN, ^monitor, :process, ^connection, _} -> :ok
      end
    end

    if result == :ok, do: :ok, else: :unresolved
  end

  defp ownership_kind(:attached), do: :attached
  defp ownership_kind({:owned, _}), do: :owned

  defp resource_request(name, scope, payload, opts),
    do: Request.resource(name, scope, payload, resource_ids(opts))

  @impl true
  def format_status(status), do: Map.put(status, :state, :redacted_endpoint)

  @impl true
  def terminate(_reason, state) do
    close_connection_permit(state)
    # Best effort only. Lifecycle's independent monitor owns reclamation after a crash.
    if state.owns_tasks, do: Process.exit(state.tasks, :shutdown)
    :ok
  end

  defp close_connection_permit(%{connection_task: %{permit: permit}}),
    do: :atomics.put(permit, 1, 0)

  defp close_connection_permit(_), do: :ok

  defp resource_ids(opts) do
    opts
    |> Keyword.put_new_lazy(:request_id, &id/0)
    |> Keyword.put_new_lazy(:attempt_id, &id/0)
    |> Keyword.put_new_lazy(:trace, fn ->
      %Snakepit.Core.Trace{
        trace_id: id(),
        span_id: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      }
    end)
  end
end
