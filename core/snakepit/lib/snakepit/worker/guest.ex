defmodule Snakepit.Worker.Guest do
  @moduledoc "One serial endpoint for linked and leased guests over inherited streams or local IPC."
  use GenServer
  require Logger
  @behaviour Snakepit.Core.Executor
  alias Snakepit.Core.{Contract, Error, Frame, Invocation, Outcome, Request, Target}

  alias Snakepit.Core.{Admission, Authority, Catalog, GuestSession, Operation, Principal, Scope}
  alias Snakepit.{Carrier, Inbox}
  alias Snakepit.Worker.Guest.State
  alias Snakepit.Worker.Publication
  defp now, do: System.monotonic_time(:millisecond)
  defp id(n \\ 16), do: Base.encode16(:crypto.strong_rand_bytes(n), case: :lower)

  def start_link(profile, adapter) do
    profile = Map.update(profile, :telemetry_sink, nil, &Snakepit.Worker.Observation.prepare/1)
    GenServer.start_link(__MODULE__, {profile, adapter})
  end

  def await_ready(pid, timeout), do: observe(pid, :ready, timeout)
  def context(pid), do: observe(pid, :context, 5000)
  def member(pid), do: observe(pid, :member, 5000)
  def stop(pid), do: observe(pid, :stop, 10_000)

  defp observe(pid, op, timeout) do
    GenServer.call(pid, op, timeout)
  catch
    :exit, _ -> {:error, Error.new(:unavailable)}
  end

  @impl Snakepit.Core.Executor
  def invoke(target, %Request{operation: %Invocation{}} = r, opts), do: offer(target, r, opts)

  def invoke(target, %Request{operation: %Operation{namespace: namespace}} = r, opts)
      when namespace != "snakepit.resource", do: offer(target, r, opts)

  def invoke(_, r, _), do: Outcome.rejected(r, :unsupported)

  @impl Snakepit.Core.Executor
  def open_scope(target, owner, opts) do
    cond do
      not Contract.id?(owner) -> {:error, Error.new(:invalid_scope)}
      true -> open_local(target, owner, opts)
    end
  end

  defp open_local(target, owner, opts) do
    case control(target, nil, "open_scope", owner, opts) do
      %Outcome{status: :completed, error: nil, value: v} ->
        Scope.from_map(v)

      %Outcome{status: :unknown} = o ->
        {:error,
         Error.new(:scope_open_unknown, "scope creation may have completed", %{
           "request_id" => o.request_id,
           "attempt_id" => o.attempt_id,
           "trace_id" => o.trace.trace_id
         })}

      %Outcome{error: e} ->
        {:error, e}
    end
  end

  @impl Snakepit.Core.Executor
  def release(target, scope, handles, opts), do: control(target, scope, "release", handles, opts)
  @impl Snakepit.Core.Executor
  def close_scope(target, scope, opts), do: control(target, scope, "close_scope", nil, opts)

  defp control(target, scope, name, payload, opts) do
    opts =
      opts
      |> Keyword.put_new_lazy(:request_id, fn -> id() end)
      |> Keyword.put_new_lazy(:attempt_id, fn -> id() end)
      |> Keyword.put_new_lazy(:trace, fn ->
        %Snakepit.Core.Trace{trace_id: id(), span_id: id(8)}
      end)
      |> Keyword.put_new(:budget_ms, Request.default_budget_ms())

    r = %Request{
      request_id: opts[:request_id],
      attempt_id: opts[:attempt_id],
      trace: opts[:trace],
      budget_ms: opts[:budget_ms],
      requirements: if(name == "open_scope", do: opts[:requirements]),
      scope: scope,
      operation: %Operation{namespace: "snakepit.resource", name: name, payload: payload}
    }

    offer(target, r, opts)
  end

  defp offer(target, r, opts) do
    case opts[:gate] do
      {pid, table, ^target} -> submit(pid, table, r, opts[:reservation])
      _ -> Outcome.rejected(r, :invalid_target)
    end
  end

  defp submit(pid, inbox, r, reservation) do
    entered = now()

    with :ok <- Request.ingress(r), true <- valid_ids?(r) do
      at =
        if reservation,
          do: min(elem(reservation, 1), entered + r.budget_ms),
          else: entered + r.budget_ms

      token = :erlang.monitor(:process, pid, [{:alias, :demonitor}])

      try do
        posted =
          case reservation do
            nil ->
              Inbox.post(inbox, {:direct, token, r, at})

            {grant, _} ->
              send(grant, {:claim, grant, self(), token, r, at})
              true
          end

        if posted do
          receive do
            {^token, %Publication{} = publication} ->
              case Publication.accept(publication) do
                %Outcome{status: :completed} = result -> await_return(token, result, at)
                failure -> failure
              end

            {^token, %Outcome{} = result} ->
              await_return(token, result, at)

            {:DOWN, ^token, _, _, _} ->
              Outcome.unknown(r, :endpoint_lost)
          after
            max(0, at - now()) -> Outcome.unknown(r, :deadline)
          end
        else
          Outcome.rejected(r, :busy)
        end
      after
        Process.demonitor(token, [:flush])

        # At most one terminal receipt and one return signal may have arrived
        # as the original deadline or publication call expired.
        receive do
          {^token, _} -> :ok
        after
          0 -> :ok
        end

        receive do
          {:call_return, ^token} -> :ok
        after
          0 -> :ok
        end
      end
    else
      false -> Outcome.rejected(r, :invalid_correlation)
      {:error, e} -> Outcome.rejected(r, e)
    end
  end

  # Return a known result even if its ACK fails, the endpoint dies, or the
  # original budget expires. In the healthy case do not return ahead of the
  # caller's own admission cell becoming reusable.
  defp await_return(token, result, deadline) do
    receive do
      {:call_return, ^token} -> result
      {:DOWN, ^token, _, _, _} -> result
    after
      max(0, deadline - now()) -> result
    end
  end

  defp valid_ids?(r) do
    Contract.id?(r.request_id) and Contract.id?(r.attempt_id) and
      Enum.all?(
        [{r.trace.trace_id, 32}, {r.trace.span_id, 16}] ++
          if(r.trace.parent_span_id, do: [{r.trace.parent_span_id, 16}], else: []),
        fn {v, n} ->
          is_binary(v) and byte_size(v) == n and v != String.duplicate("0", n) and
            Regex.match?(~r/\A[a-f0-9]+\z/, v)
        end
      )
  end

  @impl GenServer
  def init({profile, adapter}) do
    target = %Target{authority_id: id(), selector: {:worker, profile.id}}

    secret = :crypto.strong_rand_bytes(32)

    proof =
      case Map.get(profile, :channel, :stdio) do
        {:carrier, Snakepit.Carrier.TLS, _} -> secret
        _ -> nil
      end

    profile = Map.merge(profile, %{bootstrap_secret: secret, launch_secret: proof})
    hello = GuestSession.hello(profile, target.authority_id, id(), id())

    logical =
      State.new(
        profile,
        %{sid: :crypto.strong_rand_bytes(16), target: target, hello: hello},
        now()
      )

    shell = %{
      state: logical,
      adapter: adapter,
      custody: nil,
      carrier: nil,
      local: nil,
      table: Inbox.new(1),
      timers: %{},
      monitors: %{},
      preparation: nil,
      carrier_preparation: nil,
      carrier_retirement: nil,
      queue: :queue.new(),
      budget: 32,
      stopping: false
    }

    {:ok, enqueue(shell, [{:event, :start}]), {:continue, :drain}}
  end

  @impl GenServer
  def handle_continue(:drain, shell), do: drain(shell)

  defp drain(%{budget: 0} = shell) do
    send(self(), :drain_effects)
    {:noreply, %{shell | budget: 32}}
  end

  defp drain(shell) do
    case :queue.out(shell.queue) do
      {{:value, {:event, event}}, queue} ->
        next = transition(%{shell | queue: queue, budget: shell.budget - 1}, event)
        {:noreply, next, {:continue, :drain}}

      {{:value, {:effect, command}}, queue} ->
        next = effect(%{shell | queue: queue, budget: shell.budget - 1}, command)
        {:noreply, next, {:continue, :drain}}

      {:empty, _} ->
        if shell.stopping and is_nil(shell.preparation) and
             is_nil(shell.carrier_preparation) and is_nil(shell.carrier_retirement),
           do: {:stop, :normal, shell},
           else: {:noreply, %{shell | budget: 32}}
    end
  end

  defp enqueue(shell, entries),
    do: %{shell | queue: Enum.reduce(entries, shell.queue, &:queue.in/2)}

  defp prepend(shell, entries),
    do: %{shell | queue: :queue.join(:queue.from_list(entries), shell.queue)}

  defp react(shell, event), do: {:noreply, prepend(shell, [{:event, event}]), {:continue, :drain}}

  defp after_events(shell, effects) do
    {events, rest} = shell.queue |> :queue.to_list() |> Enum.split_while(&match?({:event, _}, &1))
    %{shell | queue: :queue.from_list(events ++ effects ++ rest)}
  end

  defp transition(shell, event) do
    tokens = for _ <- 1..32, do: make_ref()
    ids = %{packet: id(), scope: id(), write: :crypto.strong_rand_bytes(16)}
    {logical, effects} = State.step(shell.state, {:input, event, tokens, ids}, now())
    shell = %{shell | state: logical}

    shell =
      if shell.local,
        do: %{shell | local: {elem(shell.local, 0), logical.local_phase}},
        else: shell

    after_events(shell, Enum.map(effects, &{:effect, &1}))
  end

  @impl GenServer
  def handle_call(:ready, from, shell), do: react(shell, {:ready, from})
  def handle_call(:stop, from, shell), do: react(shell, {:stop, from})

  def handle_call(:context, _, %{state: %{phase: :ready} = logical} = shell),
    do: {:reply, {:ok, logical.target, [gate: {self(), shell.table, logical.target}]}, shell}

  def handle_call(:member, _, %{state: %{phase: :ready} = logical} = shell) do
    catalog = logical.profile.catalog

    eligibility = %Snakepit.Core.Eligibility{
      authority_id: logical.target.authority_id,
      worker_id: logical.profile.id,
      readiness: :workload_ready,
      admission: :available,
      catalog_id: if(catalog, do: catalog.id)
    }

    member = %{
      target: logical.target,
      executor: __MODULE__,
      pid: self(),
      eligibility: eligibility,
      refs: if(catalog, do: MapSet.new(Map.keys(catalog.entries)), else: MapSet.new()),
      bindings: if(catalog, do: Catalog.bindings(catalog), else: %{}),
      inbox: shell.table
    }

    {:reply, {:ok, member}, shell}
  end

  def handle_call({:confirm_publication, token}, {owner, _} = from, shell),
    do: react(shell, {:confirm, token, owner, from, Process.alive?(owner)})

  def handle_call(_, _, shell), do: {:reply, {:error, Error.new(:unavailable)}, shell}

  @impl GenServer
  def handle_info(:drain_effects, shell), do: drain(%{shell | budget: 32})

  def handle_info({:guest_timer, token}, shell),
    do: react(%{shell | timers: Map.delete(shell.timers, token)}, {:timer, token})

  def handle_info({:inbox, slot, wake}, shell) do
    case Inbox.take(shell.table, slot, wake) do
      {owner, {:direct, token, request, deadline}} ->
        react(shell, {:offer, owner, token, request, deadline, Process.alive?(owner)})

      {pool, {:reserve, ticket, owner, key, deadline}} ->
        grant = :erlang.alias([:reply])

        react(
          shell,
          {:reserve, pool, ticket, owner, key, deadline,
           Process.alive?(owner) and Process.alive?(pool), grant}
        )

      nil ->
        {:noreply, shell}

      _ ->
        Inbox.release(elem(shell.table, 0), slot)
        {:noreply, shell}
    end
  end

  def handle_info({:claim, grant, owner, token, request, deadline}, shell),
    do: react(shell, {:claim, grant, owner, token, request, deadline, Process.alive?(owner)})

  def handle_info({:withdraw, grant}, shell), do: react(shell, {:withdraw, grant})

  def handle_info(
        {:carrier_reserved, token, pid, result},
        %{carrier_preparation: %{token: token, pid: pid} = entry} = shell
      ) do
    # Register the exact resource before allowing transfer. The preparation
    # worker remains charged through its actual DOWN, even after this receipt.
    result = monitor_reserved(result)

    valid =
      State.pending?(shell.state, token) and shell.state.phase == :starting and
        now() < entry.deadline and not shell.stopping

    send(pid, {:carrier_adopt, token, valid})
    {:noreply, %{shell | carrier_preparation: %{entry | result: result}}}
  end

  def handle_info(
        {:carrier_handoff, token, pid, result},
        %{carrier_preparation: %{token: token, pid: pid} = entry} = shell
      ),
      do: {:noreply, %{shell | carrier_preparation: %{entry | handoff: result}}}

  def handle_info(
        {port, {:exit_status, code}},
        %{carrier_preparation: %{result: {:ok, module, %{port: port} = state, action}} = entry} =
          shell
      ) do
    # Native exit can race handoff/preparation DOWN. Preserve its sufficient
    # original-process receipt instead of losing it before carrier activation.
    result = {:ok, module, %{state | exit_status: code}, action}
    {:noreply, %{shell | carrier_preparation: %{entry | result: result}}}
  end

  def handle_info(
        {:DOWN, monitor, :process, pid, reason},
        %{carrier_preparation: %{monitor: monitor, pid: pid} = entry} = shell
      ) do
    shell = %{shell | carrier_preparation: nil}

    case {reason, entry.handoff, entry.result} do
      {:normal, :retired, _} ->
        react(shell, {:carrier_prepared, entry.token, {:error, :carrier_preparation_failed}})

      {:normal, :ok, {:ok, module, state, {:inherited_bootstrap, fields}}} when is_map(fields) ->
        {:ok, ^module, state, _} =
          monitor_reserved({:ok, module, state, {:inherited_bootstrap, fields}})

        handle =
          if module,
            do: if(function_exported?(module, :handle, 1), do: module.handle(state), else: state)

        shell = %{
          shell
          | carrier: if(module, do: {module, state}),
            local: if(module, do: {handle, :prepared})
        }

        if State.pending?(shell.state, entry.token) and shell.state.phase == :starting and
             now() < entry.deadline and carrier_alive?(module, state) do
          bootstrap =
            Snakepit.Bootstrap.encode(
              shell.state.hello["client_id"],
              shell.state.profile.bootstrap_secret,
              fields
            )

          react(shell, {:carrier_prepared, entry.token, {:ok, bootstrap}})
        else
          # The original end never restarts on late preparation. No native
          # acquire occurs; retirement owns the late listener/helper instead.
          {:noreply, retire_carrier(shell, {:prepared, entry.token}), {:continue, :drain}}
        end

      _ ->
        case entry.result do
          {:ok, module, state, _} when not is_nil(module) ->
            {:noreply,
             %{
               shell
               | carrier_retirement: %{
                   pid: pid,
                   monitor: monitor,
                   resource: {module, state},
                   notify: {:prepared, entry.token},
                   result: :unresolved
                 }
             }}

          _ ->
            # The original callback may have acquired before throwing or
            # dying without a result. No resource receipt is not no resource.
            {:noreply,
             %{
               shell
               | carrier_retirement: %{
                   pid: pid,
                   monitor: monitor,
                   resource: nil,
                   notify: {:prepared, entry.token},
                   result: :unresolved
                 }
             }}
        end
    end
  end

  def handle_info(
        {port, {:exit_status, _}} = receipt,
        %{carrier_retirement: %{resource: {Carrier.LocalPort, %{port: port}}, pid: pid}} = shell
      ) do
    send(pid, receipt)
    {:noreply, shell}
  end

  def handle_info(
        {:carrier_retired, pid, result},
        %{carrier_retirement: %{pid: pid} = entry} = shell
      ),
      do: {:noreply, %{shell | carrier_retirement: %{entry | result: result}}}

  def handle_info(
        {:DOWN, monitor, :process, pid, reason},
        %{carrier_retirement: %{monitor: monitor, pid: pid} = entry} = shell
      ) do
    if reason == :normal and entry.result == :ok do
      shell = %{shell | carrier_retirement: nil}

      event =
        case entry.notify do
          {:prepared, token} -> {:carrier_prepared, token, {:error, :carrier_preparation_failed}}
          :retired -> :carrier_retired
        end

      react(shell, event)
    else
      # Failed close has no sufficient disposal receipt. Keep the one original
      # resource and charge; it cannot become replacement capacity.
      {:noreply, %{shell | carrier_retirement: %{entry | result: :unresolved}}}
    end
  end

  def handle_info(
        {:guest_prepared, token, pid, result},
        %{preparation: %{token: token, pid: pid} = entry} = shell
      ),
      do: {:noreply, %{shell | preparation: %{entry | result: result}}}

  def handle_info(
        {:DOWN, monitor, :process, pid, reason},
        %{preparation: %{monitor: monitor, pid: pid} = entry} = shell
      ) do
    result =
      if reason == :normal and entry.result != nil,
        do: entry.result,
        else: {:error, Error.new(:admission_denied)}

    react(%{shell | preparation: nil}, {:prepared, entry.token, result})
  end

  def handle_info({:DOWN, actual, :process, pid, _} = message, shell) do
    case Map.pop(shell.monitors, actual) do
      {nil, _} -> carrier_or_adapter_message(shell, message)
      {token, monitors} -> react(%{shell | monitors: monitors}, {:down, token, pid})
    end
  end

  def handle_info(message, shell), do: carrier_or_adapter_message(shell, message)

  defp carrier_or_adapter_message(%{carrier: {mod, cstate}} = shell, message) do
    case mod.handle_info(cstate, message) do
      {:frame, bytes, next_cstate} ->
        react(%{shell | carrier: {mod, next_cstate}}, {:local, bytes})

      {:lost, next_cstate} ->
        react(%{shell | carrier: {mod, next_cstate}}, :local_lost)

      {:noop, next_cstate} ->
        {:noreply, %{shell | carrier: {mod, next_cstate}}}

      :unmatched ->
        adapter_message(shell, message)
    end
  end

  defp carrier_or_adapter_message(shell, message), do: adapter_message(shell, message)

  defp adapter_message(%{custody: nil} = shell, _), do: {:noreply, shell}

  defp adapter_message(shell, message) do
    case shell.adapter.message(shell.custody, message) do
      :unmatched ->
        {:noreply, shell}

      {custody, events} ->
        next = %{shell | custody: custody}

        {:noreply, prepend(next, Enum.map(events, &{:event, {:custody, &1}})),
         {:continue, :drain}}
    end
  end

  defp returned(shell, custody, events) do
    # Install the newest effect state before any completion can trigger policy.
    prepend(%{shell | custody: custody}, Enum.map(events, &{:event, {:custody, &1}}))
  end

  defp effect(shell, {:begin, token, deadline}) do
    if State.pending?(shell.state, token) do
      {custody, events} =
        shell.adapter.begin(shell.state.profile, shell.state.sid, deadline, token)

      returned(shell, custody, events)
    else
      shell
    end
  end

  defp effect(shell, {:custody, token, command, deadline, trace}) do
    cond do
      not State.pending?(shell.state, token) ->
        shell

      match?({:write, _, _, _}, command) and dispatch_blocked?(shell) ->
        refuse_dispatch(shell)

      true ->
        {custody, events} = shell.adapter.command(shell.custody, token, command, deadline, trace)
        returned(shell, custody, events)
    end
  end

  defp effect(%{preparation: nil} = shell, {:prepare, token, catalog, request, handles}) do
    if State.pending?(shell.state, token) do
      owner = self()
      state = shell.state

      {pid, monitor} =
        spawn_monitor(fn ->
          # Arbitrary policy return values never enter the control mailbox.
          # Preparation has one owner and remains charged through this DOWN.
          result = prepare_admitted(state, catalog, request, handles)
          send(owner, {:guest_prepared, token, self(), result})
        end)

      %{shell | preparation: %{token: token, pid: pid, monitor: monitor, result: nil}}
      |> prepend([{:event, {:preparation_started, token}}])
    else
      shell
    end
  end

  defp effect(shell, {:prepare, token, _, _, _}),
    do: prepend(shell, [{:event, {:prepared, token, {:error, Error.new(:busy)}}}])

  defp effect(shell, {:encode, token, packet}) do
    if State.pending?(shell.state, token),
      do:
        prepend(shell, [{:event, {:encoded, token, encode(packet, shell.state.selected_limits)}}]),
      else: shell
  end

  defp effect(
         %{carrier_preparation: nil, carrier: nil, carrier_retirement: nil} = shell,
         {:prepare_carrier, token, deadline}
       ) do
    if State.pending?(shell.state, token) do
      profile = shell.state.profile
      owner = self()

      context = %{
        owner: token,
        recipient: owner,
        deadline: deadline,
        limits: shell.state.hello["limits"],
        client_id: shell.state.hello["client_id"],
        launch_secret: profile.bootstrap_secret,
        transport_config: Map.get(profile, :transport_config, %{})
      }

      channel = Map.get(profile, :channel, :stdio)
      {pid, monitor} = spawn_monitor(fn -> prepare_carrier(owner, token, channel, context) end)

      %{
        shell
        | carrier_preparation: %{
            pid: pid,
            monitor: monitor,
            token: token,
            deadline: deadline,
            result: nil,
            handoff: nil
          }
      }
    else
      shell
    end
  end

  defp effect(shell, {:prepare_carrier, token, _}),
    do: prepend(shell, [{:event, {:carrier_prepared, token, {:error, :carrier_busy}}}])

  defp effect(shell, {:bind_carrier, token, facts}) do
    case shell.carrier do
      nil ->
        prepend(shell, [{:event, {:carrier_bound, token, :ok}}])

      {module, state} ->
        case module.bind(state, %{
               custody_ref: facts.custody_ref,
               os_pid: facts.os_pid,
               attached: false
             }) do
          {:ok, state, _evidence} ->
            prepend(%{shell | carrier: {module, state}}, [{:event, {:carrier_bound, token, :ok}}])

          _ ->
            prepend(shell, [{:event, {:carrier_bound, token, :error}}])
        end
    end
  end

  defp effect(shell, {:carrier_send, token, bytes, deadline}) do
    cond do
      not State.pending?(shell.state, token) ->
        shell

      dispatch_blocked?(shell) ->
        refuse_dispatch(shell)

      true ->
        case {now() < deadline, shell.carrier} do
          {true, {mod, cstate}} ->
            {result, next_cstate} =
              mod.send_frame(
                Carrier.deadline(cstate, deadline, Frame.body_limit(shell.state.selected_limits)),
                bytes
              )

            prepend(%{shell | carrier: {mod, next_cstate}}, [{:event, {:carrier, token, result}}])

          _ ->
            prepend(shell, [{:event, {:carrier, token, :lost}}])
        end
    end
  end

  defp effect(shell, :local_close) do
    retire_carrier(shell, :retired)
  end

  defp effect(shell, {:evidence, metadata}) do
    Snakepit.Worker.Observation.emit(
      Map.get(shell.state.profile, :telemetry_sink),
      [:snakepit, :attempt, :evidence],
      %{},
      metadata
    )

    shell
  end

  defp effect(shell, {:timer, token, deadline}) do
    timer = Process.send_after(self(), {:guest_timer, token}, max(0, deadline - now()))
    %{shell | timers: Map.put(shell.timers, token, timer)}
  end

  defp effect(shell, {:cancel_timer, token}) do
    {timer, timers} = Map.pop(shell.timers, token)
    if timer, do: Process.cancel_timer(timer)
    %{shell | timers: timers}
  end

  defp effect(shell, {:monitor, token, pid}),
    do: %{shell | monitors: Map.put(shell.monitors, Process.monitor(pid), token)}

  defp effect(shell, {:demonitor, token}) do
    case Enum.find(shell.monitors, fn {_, logical} -> logical == token end) do
      {actual, ^token} ->
        Process.demonitor(actual, [:flush])
        %{shell | monitors: Map.delete(shell.monitors, actual)}

      nil ->
        shell
    end
  end

  defp effect(shell, {:reply, from, result}),
    do:
      (
        GenServer.reply(from, result)
        shell
      )

  defp effect(shell, {:deliver, token, result}),
    do:
      (
        send(token, {token, result})
        shell
      )

  defp effect(shell, {:call_return, token}) do
    send(token, {:call_return, token})
    shell
  end

  defp effect(shell, {:publication, token, owner, deadline, result, failure}) do
    publication = %Publication{
      endpoint: self(),
      token: token,
      owner: owner,
      deadline: deadline,
      result: result,
      failure: failure
    }

    send(token, {token, publication})
    shell
  end

  defp effect(shell, {:grant, pool, ticket, grant, deadline}) do
    send(
      pool,
      {:grant, ticket, self(),
       [gate: {self(), shell.table, shell.state.target}, reservation: {grant, deadline}]}
    )

    shell
  end

  defp effect(shell, {:unalias, alias_ref}),
    do:
      (
        :erlang.unalias(alias_ref)
        shell
      )

  defp effect(shell, {:send, pid, {:disposition, ticket, :self, reason}}),
    do:
      (
        send(pid, {:disposition, ticket, self(), reason})
        shell
      )

  defp effect(%{stopping: true} = shell, :release_lane), do: shell

  defp effect(shell, :release_lane),
    do:
      (
        Inbox.release(elem(shell.table, 0), 0)
        shell
      )

  defp effect(shell, {:refresh, token, owner}),
    do: prepend(shell, [{:event, {:refreshed, token, Process.alive?(owner)}}])

  defp effect(shell, {:diagnostic, code, facts}) do
    Logger.debug(%{message: "guest stream diagnostic", code: code, diagnostic: facts})
    shell
  end

  defp effect(shell, :shutdown) do
    # A stale context can still post until the owner exits. Withdraw the
    # admission cell before replying to stop, even if the drain yields.
    :ets.delete(elem(shell.table, 0), 0)
    %{shell | stopping: true}
  end

  defp prepare_carrier(owner, token, channel, context) do
    monitor = Process.monitor(owner)

    result =
      try do
        case channel do
          :stdio -> {:ok, nil, nil, {:inherited_bootstrap, %{}}}
          _ -> Carrier.open(channel, context)
        end
      rescue
        _ -> {:uncertain, :carrier_preparation_failed}
      catch
        _, _ -> {:uncertain, :carrier_preparation_failed}
      end

    send(owner, {:carrier_reserved, token, self(), result})

    handoff =
      receive do
        {:carrier_adopt, ^token, true} ->
          if now() < context.deadline do
            case result do
              {:ok, nil, _, _} -> :ok
              {:ok, module, state, _} -> Carrier.handoff(module, state, owner)
              _ -> :error
            end
          else
            :error
          end

        {:carrier_adopt, ^token, false} ->
          :error

        {:DOWN, ^monitor, :process, ^owner, _} ->
          :error
      after
        max(0, context.deadline - now()) -> :error
      end

    handoff =
      if handoff != :ok do
        retired =
          case result do
            {:ok, module, state, _} when not is_nil(module) -> Carrier.retire(module, state)
            {:uncertain, _} -> :unresolved
            _ -> :ok
          end

        if retired == :ok, do: :retired, else: :unresolved
      else
        :ok
      end

    send(owner, {:carrier_handoff, token, self(), handoff})
  end

  defp monitor_reserved({:ok, module, state, action} = result) when not is_nil(module) do
    resource = Carrier.resource(module, state)

    if is_pid(resource) or is_port(resource) do
      if is_reference(state[:monitor]), do: Process.demonitor(state.monitor, [:flush])
      {:ok, module, Map.put(state, :monitor, Carrier.monitor(resource)), action}
    else
      result
    end
  end

  defp monitor_reserved(result), do: result

  defp carrier_alive?(nil, _), do: true

  defp carrier_alive?(module, state) do
    case Carrier.resource(module, state) do
      resource when is_pid(resource) -> Process.alive?(resource)
      resource when is_port(resource) -> Port.info(resource) != nil
      _ -> true
    end
  end

  defp retire_carrier(%{carrier_retirement: retirement} = shell, _) when not is_nil(retirement),
    do: shell

  defp retire_carrier(%{carrier: nil} = shell, notify) do
    event =
      case notify do
        {:prepared, token} -> {:carrier_prepared, token, {:error, :carrier_preparation_failed}}
        :retired -> :carrier_retired
      end

    prepend(shell, [{:event, event}])
  end

  defp retire_carrier(%{carrier: {module, state}} = shell, notify) do
    owner = self()
    token = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        result =
          receive do
            {:carrier_retire, ^token, :ok} -> Carrier.retire(module, state)
            {:carrier_retire, ^token, _} -> :unresolved
          end

        send(owner, {:carrier_retired, self(), result})
      end)

    # Peer EOF can queue exit_status here before close starts. Keep the relay
    # connected to this owner until exit and forward its receipt to the waiter.
    handoff = if module == Carrier.LocalPort, do: :ok, else: Carrier.handoff(module, state, pid)
    send(pid, {:carrier_retire, token, handoff})

    %{
      shell
      | carrier: nil,
        local: nil,
        carrier_retirement: %{
          pid: pid,
          monitor: monitor,
          resource: {module, state},
          notify: notify,
          result: nil
        }
    }
  end

  defp prepare_admitted(state, catalog, request, handles) do
    profile = state.profile

    principal =
      struct!(Principal, %{
        kind:
          if(profile.principal["kind"] == "local_host", do: :local_host, else: :authenticated),
        subject: profile.principal["subject"],
        tenant: profile.principal["tenant"],
        delegation_id: profile.principal["delegation_id"]
      })

    mode =
      case Map.get(profile, :access_profile, "contract_bound") do
        "contract_bound" -> :contract_bound
        "trusted_dynamic" -> :trusted_dynamic
        "constrained_service" -> :constrained_service
      end

    catalog = if mode == :contract_bound, do: catalog

    with {:ok, prepared} <-
           Authority.prepare(catalog, request, handles, state.selected_limits["live_handles"]) do
      access = Admission.access(principal, prepared)
      authority = state.session

      evidence = %Admission.Evidence{
        authority: authority,
        deployment_id: prepared.deployment_id || profile.digest,
        bindings: if(catalog, do: Catalog.bindings(catalog), else: %{}),
        isolation: :external,
        capabilities: state.hello["required_capabilities"] |> Map.new(&{&1, true})
      }

      cleanup =
        prepared.operation.namespace == "snakepit.resource" and
          prepared.operation.name in ["release", "close_scope"]

      policy =
        case {cleanup, Map.get(profile, :admission_policy)} do
          {true, _} ->
            :ok

          {false, fun} when is_function(fun, 3) ->
            with {:ok, trusted, grant} <- fun.(request, authority, access),
                 do: Admission.check(request, authority, access, trusted, grant)

          {false, nil} ->
            if principal == Principal.local() and mode == :contract_bound and
                 get_in(state.facts, [:original_identity, "mode"]) == "local_direct",
               do: :ok,
               else: {:error, Error.new(:admission_denied)}
        end

      selection = %{
        authority: authority,
        access: access,
        deadline: state.active.deadline,
        caller_alive: Process.alive?(state.active.owner),
        lane_reserved: state.lane,
        resources_authorized: true,
        session_live: GuestSession.usable?(state.guest_grant, now(), state.active.deadline),
        profile: mode
      }

      with :ok <- Admission.final(request, selection, evidence, policy, now()),
           do: {:ok, prepared}
    else
      {:error, %Error{} = error} ->
        if Outcome.valid_for?(Outcome.rejected(request, error), request),
          do: {:error, error},
          else: {:error, Error.new(:admission_denied)}

      _ ->
        {:error, Error.new(:admission_denied)}
    end
  rescue
    _ -> {:error, Error.new(:admission_denied)}
  catch
    _, _ -> {:error, Error.new(:admission_denied)}
  end

  defp dispatch_blocked?(%{state: %{active: nil}}), do: false

  defp dispatch_blocked?(%{state: %{active: active} = state}),
    do:
      now() >= active.deadline or not Process.alive?(active.owner) or
        not GuestSession.usable?(state.guest_grant, now(), active.deadline)

  defp refuse_dispatch(%{state: %{active: active}} = shell) do
    event =
      if now() >= active.deadline,
        do: {:timer, active.timer},
        else: {:down, active.monitor, active.owner}

    prepend(shell, [{:event, event}])
  end

  defp encode(packet, limits) do
    {:ok, Frame.encode(packet, limits: Frame.session_limits(limits))}
  rescue
    _ in [ArgumentError, FunctionClauseError, MatchError, ErlangError] -> {:error, :invalid_frame}
  end

  defp close_carrier({mod, cstate}), do: mod.close(cstate)
  defp close_carrier(nil), do: :ok

  @impl GenServer
  def terminate(_, shell) do
    Enum.each(shell.timers, fn {_, timer} -> Process.cancel_timer(timer) end)
    Enum.each(shell.monitors, fn {monitor, _} -> Process.demonitor(monitor, [:flush]) end)
    close_carrier(shell.carrier)
    if shell.custody, do: shell.adapter.terminate(shell.custody)
    :ok
  end
end
