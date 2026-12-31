defmodule Snakepit.Binding.Guest.Session do
  @moduledoc false
  use GenServer
  alias Snakepit.{Carrier, Inbox}
  alias Snakepit.Core.{Error, Frame, GuestMessage, GuestSession, Operation, Outcome, Request}
  defp now, do: System.monotonic_time(:millisecond)
  defp id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
  def ready(pid, end_at), do: GenServer.call(pid, :ready, max(1, end_at - now()))
  def execute(pid, request) do
    end_at = now() + request.budget_ms
    case Inbox.call(pid, __MODULE__, {request, end_at}, end_at) do
      {:reply, result} -> result
      :full -> {:error, :not_dispatched, Error.new(:busy)}
      :unavailable -> {:error, :not_dispatched, Error.new(:session_lost)}
      {:lost, _} -> {:error, :possibly_dispatched, Error.new(:session_lost)}
    end
  end
  def close(pid), do: control(pid, :close)
  def abandon(pid), do: control(pid, :abandon)
  defp control(pid, op) do
    GenServer.call(pid, op, 8500)
  catch :exit, _ -> {:error, Error.new(:cleanup_unconfirmed)} end

  @impl true
  def init({options, owner, end_at}) do
    profile = Map.merge(options.profile, %{ttl: nil, channel: options.channel})
    authority = Map.fetch!(options, :authority_id)
    epoch = Map.fetch!(options, :authority_epoch)
    hello = GuestSession.hello(profile, authority, id(), epoch)
    context = %{owner: make_ref(), deadline: end_at, limits: hello["limits"],
      client_id: hello["client_id"], launch_secret: nil, transport_config: options.transport_config}
    with {:ok, module, carrier, _} <- Carrier.open(options.channel, context),
         {:ok, carrier, _} <- bind_or_retire(module, carrier) do
      timer = Process.send_after(self(), :startup_expired, max(0, end_at - now()))
      {:ok, %{owner: owner, owner_monitor: Process.monitor(owner), ref: make_ref(), profile: profile,
        module: module, carrier: carrier, inbox: Inbox.install(__MODULE__, 1), phase: :starting,
        hello: hello, hello_origin: nil, startup_end: end_at, startup_timer: timer, ready_waiter: nil,
        sequence: 0, fence: nil, grant: nil, selected: nil, packet: nil, pending: nil,
        recent: nil, last_attempt: nil, input: "", close_waiter: nil, cleanup_end: nil,
        operations: Map.get(options, :operations, %{})}}
    else _ -> {:stop, Error.new(:carrier_preparation_failed)} end
  end

  defp bind_or_retire(module, carrier) do
    case module.bind(carrier, %{custody_ref: nil, attached: true}) do
      {:ok, _, _} = result -> result
      error ->
        Carrier.retire(module, carrier)
        error
    end
  end
  @impl true
  def handle_call(:ready, _from, %{phase: :ready} = state), do: {:reply, {:ok, hello(state)}, state}
  def handle_call(:ready, from, %{phase: :starting, ready_waiter: nil} = state),
    do: {:noreply, %{state | ready_waiter: from}}
  def handle_call(:ready, _, state), do: {:reply, {:error, Error.new(:unavailable)}, state}
  def handle_call(:abandon, _, %{pending: pending} = state) when not is_nil(pending) do
    end_at = state.cleanup_end || now() + 8000
    Process.send_after(self(), :retired_end, max(0, end_at - now()))
    {:reply, :ok, lost(%{state | phase: :retired, recent: %{pending | from: nil}, pending: nil, cleanup_end: end_at})}
  end
  def handle_call(:abandon, _, %{phase: :retired} = state), do: {:reply, :ok, retirement_window(state)}
  def handle_call(:abandon, _, state), do: {:stop, :normal, :ok, lost(state)}
  def handle_call(:close, from, %{phase: :ready, pending: nil} = state) do
    end_at = now() + 8000
    packet = GuestMessage.request("close", id(), %{"fence" => state.fence}, state.sequence + 1)
    send_packet(%{state | phase: :closing, close_waiter: from, cleanup_end: end_at}, packet, end_at)
  end
  def handle_call(:close, _, state), do: {:stop, :normal, {:error, Error.new(:cleanup_unconfirmed)}, lost(state)}
  def handle_call(_, _, state), do: {:reply, {:error, Error.new(:unsupported)}, state}

  @impl true
  def handle_info({:inbox, 0, wake}, state), do: Inbox.accept(state.inbox, 0, wake, state, &submit/3)
  def handle_info(:retired_end, state), do: {:stop, :normal, state}
  def handle_info(:startup_expired, %{phase: :starting} = state), do: stop(state, :startup_expired)
  def handle_info(:startup_expired, state), do: {:noreply, state}
  def handle_info(:grant_expired, state), do: stop(state, :grant_expired)
  def handle_info({:attempt_expired, call}, %{packet: %{"call_id" => call}, pending: pending} = state)
      when not is_nil(pending) do
    GenServer.reply(pending.from, {:error, :possibly_dispatched, Error.new(:deadline_exceeded)})
    recent = %{pending | from: nil}
    {:noreply, retirement_window(%{state | pending: nil, recent: recent, phase: :retired})}
  end
  def handle_info({:attempt_expired, _}, state), do: {:noreply, state}
  def handle_info({:close_expired, call}, %{packet: %{"call_id" => call}, phase: :closing} = state),
    do: stop(state, :cleanup_unconfirmed)
  def handle_info({:close_expired, _}, state), do: {:noreply, state}
  def handle_info({:DOWN, monitor, :process, _, _}, %{owner_monitor: monitor} = state),
    do: {:stop, :normal, lost(state)}
  def handle_info(message, state) do
    case state.module.handle_info(state.carrier, message) do
      {:frame, "connected", carrier} when state.phase == :starting ->
        packet = GuestMessage.request("hello", id(), state.hello, 0)
        send_packet(%{state | carrier: carrier, hello_origin: state.hello_origin || now()}, packet, state.startup_end)
      {:frame, bytes, carrier} -> receive_frame(%{state | carrier: carrier}, bytes)
      {:lost, carrier} -> stop(%{state | carrier: carrier}, :session_lost)
      {:noop, carrier} -> {:noreply, %{state | carrier: carrier}}
      :unmatched -> {:noreply, state}
    end
  end

  defp hello(state) do
    catalog = state.profile[:catalog]
    operations = Map.put(state.operations, "snakepit.resource", state.selected["capabilities"]["scoped_buffer"])
    %{worker_id: state.fence["worker_id"], incarnation_id: state.fence["incarnation_id"],
      authority_epoch: state.fence["authority_epoch"], session_id: state.fence["session_id"],
      binding_ref: state.ref, event_source: self(), protocol_version: 4, fence: state.fence,
      capabilities: %{"capability_schema" => "snakepit.capabilities/1", "operations" => operations,
        "catalog_id" => if(catalog, do: catalog.id), "guest" => state.selected["capabilities"],
        "limits" => state.selected["limits"]}}
  end
  defp submit({%Request{} = request, end_at}, from, state) do
    cond do
      state.phase != :ready or state.pending != nil -> {:reply, {:error, :not_dispatched, Error.new(:session_lost)}, state}
      not GuestSession.usable?(state.grant, now(), end_at) -> {:reply, {:error, :not_dispatched, Error.new(:grant_expired)}, state}
      request.attempt_id == state.last_attempt -> {:reply, {:error, :not_dispatched, Error.new(:attempt_identity_reused)}, state}
      state.sequence == 18_446_744_073_709_551_615 -> {:reply, {:error, :not_dispatched, Error.new(:delivery_sequence_exhausted)}, state}
      true ->
        op = resource_operation(request.operation)
        wire = GuestMessage.invocation(request, op, end_at - now())
        packet = GuestMessage.request("invoke", id(), %{"fence" => state.fence, "request" => wire}, state.sequence + 1)
        pending = %{from: from, request: request, wire: wire, packet: packet, deadline: end_at, operation: op,
          timer: Process.send_after(self(), {:attempt_expired, packet["call_id"]}, max(0, end_at - now()))}
        send_packet(%{state | pending: pending, last_attempt: request.attempt_id}, packet, end_at)
    end
  rescue _ -> {:reply, {:error, :not_dispatched, Error.new(:invalid_request)}, state} end
  defp resource_operation(%Operation{namespace: "snakepit.resource", name: "open_scope", payload: %{"scope" => scope}} = op),
    do: %{op | payload: scope}
  defp resource_operation(%Operation{namespace: "snakepit.resource", name: "release", payload: %{"handles" => handles}} = op),
    do: %{op | payload: Enum.map(handles, fn h -> {:ok, handle} = Snakepit.Core.Handle.from_map(h); handle end)}
  defp resource_operation(%Operation{namespace: "snakepit.resource", name: "close_scope"} = op), do: %{op | payload: nil}
  defp resource_operation(op), do: op

  defp send_packet(state, packet, deadline) do
    encoded = Frame.encode(packet, limits: if(state.selected, do: state.selected["limits"]))
    case state.module.send_frame(Carrier.deadline(state.carrier, deadline), encoded) do
      {:accepted, carrier} ->
        if packet["method"] == "invoke" do
          send(state.owner, {:snakepit_binding_delivery, state.ref,
            state.pending.request.request_id, state.pending.request.attempt_id, correlation(packet, state.fence)})
        end
        if packet["method"] == "close", do: Process.send_after(self(), {:close_expired, packet["call_id"]}, max(0, deadline - now()))
        {:noreply, %{state | carrier: carrier, packet: packet, sequence: String.to_integer(packet["delivery_seq"]), input: ""}}
      {_, carrier} -> stop(%{state | carrier: carrier}, :delivery_refused)
    end
  rescue _ -> stop(state, :encoding_failed) end

  defp receive_frame(%{packet: packet} = state, bytes) when not is_nil(packet) do
    case Frame.feed(state.input, bytes, request: packet, limits: if(state.selected, do: state.selected["limits"])) do
      {:ok, [], input} -> {:noreply, %{state | input: input}}
      {:ok, [reply], ""} -> terminal(%{state | input: ""}, reply)
      _ -> stop(state, :invalid_guest_frame)
    end
  end
  defp receive_frame(state, _), do: stop(state, :unsolicited_guest_frame)
  defp terminal(%{phase: :starting} = state, reply) do
    with {:ok, _} <- GuestMessage.reply(reply, state.packet),
         {:ok, grant} <- GuestSession.admit(reply, state.packet, state.hello_origin, now(), nil) do
      Process.cancel_timer(state.startup_timer)
      Process.send_after(self(), :grant_expired, max(0, min(grant.until, grant.hard) - now()))
      next = %{state | phase: :ready, selected: reply["body"], fence: reply["body"]["fence"], grant: grant, packet: nil}
      if state.ready_waiter, do: GenServer.reply(state.ready_waiter, {:ok, hello(next)})
      {:noreply, %{next | ready_waiter: nil}}
    else _ -> stop(state, :invalid_hello) end
  end
  defp terminal(%{phase: :closing} = state, reply) do
    with {:ok, %{"fence" => fence, "cleanup" => cleanup} = body} <- GuestMessage.reply(reply, state.packet),
         true <- map_size(body) == 2 and fence == state.fence and GuestSession.cleanup?(cleanup) do
      answer = if cleanup == %{"state" => "complete"}, do: :ok,
        else: {:error, Error.new(:cleanup_unconfirmed, "Guest cleanup remains unresolved", cleanup)}
      if state.close_waiter, do: GenServer.reply(state.close_waiter, answer)
      {:stop, :normal, %{state | close_waiter: nil}}
    else _ -> stop(state, :invalid_close) end
  end
  defp terminal(state, reply) do
    pending = state.pending || state.recent
    if pending do
      case GuestMessage.reply(reply, pending.packet) do
        {:ok, %{"fence" => fence, "outcome" => terminal} = body} when fence == state.fence and map_size(body) == 2 ->
          # The Endpoint owns semantic assessment and caller settlement; the
          # private session checks transport correlation only.
          outcome = GuestMessage.settle(pending.request, nil, pending.wire, terminal)
          deliver_terminal(state, pending, reply, outcome)
        {:refused, fence, "not_dispatched", error} when fence == state.fence ->
          with {:ok, details} <- GuestMessage.unwrap(error["details"]), true <- is_map(details) do
            finish(state, pending, {:error, :not_dispatched, Error.new(error["code"], error["message"], details)})
          else _ -> stop(state, :invalid_guest_refusal) end
        _ -> stop(state, :invalid_guest_reply)
      end
    else stop(state, :uncorrelated_guest_reply) end
  end
  defp deliver_terminal(state, pending, reply, %Outcome{} = outcome) do
    outcome = %{outcome | worker: %{worker_id: state.fence["worker_id"], incarnation_id: state.fence["incarnation_id"]}}
    outcome = case {pending.operation, outcome} do
      {%Operation{namespace: "snakepit.resource", name: "open_scope", payload: scope}, %Outcome{status: :completed, value: scope, error: nil}} -> %{outcome | value: nil}
      _ -> outcome
    end
    <<_::32, payload::binary>> = Frame.encode(reply)
    if state.pending == nil or now() >= pending.deadline do
      if state.pending, do: GenServer.reply(pending.from, {:error, :possibly_dispatched, Error.new(:deadline_exceeded)})
      correlation = correlation(pending.packet, state.fence)
      send(state.owner, {:snakepit_binding_terminal, state.ref, correlation, outcome, :crypto.hash(:sha256, payload)})
      {:noreply, retirement_window(%{state | pending: nil, recent: %{pending | from: nil}, packet: pending.packet, phase: :retired})}
    else
      send(state.owner, {:snakepit_binding_terminal, state.ref,
        correlation(pending.packet, state.fence), outcome, :crypto.hash(:sha256, payload)})
      finish(state, pending, outcome)
    end
  end
  defp deliver_terminal(state, _, _, _), do: stop(state, :invalid_guest_outcome)
  defp finish(state, pending, result) do
    Process.cancel_timer(pending.timer)
    if pending.from, do: GenServer.reply(pending.from, result)
    {:noreply, %{state | pending: nil, packet: nil, recent: nil}}
  end
  defp correlation(packet, fence),
    do: %{call_id: packet["call_id"], delivery_seq: packet["delivery_seq"], fence: fence}
  defp retirement_window(%{cleanup_end: nil} = state) do
    end_at = now() + 8000
    Process.send_after(self(), :retired_end, max(0, end_at - now()))
    %{state | cleanup_end: end_at}
  end
  defp retirement_window(state), do: state
  defp stop(state, reason) do
    if state.ready_waiter, do: GenServer.reply(state.ready_waiter, {:error, Error.new(reason)})
    if state.close_waiter, do: GenServer.reply(state.close_waiter, {:error, Error.new(reason)})
    if state.pending, do: GenServer.reply(state.pending.from, {:error, :possibly_dispatched, Error.new(reason)})
    {:stop, :normal, lost(%{state | pending: nil, ready_waiter: nil, close_waiter: nil})}
  end
  defp lost(state) do
    if state.fence, do: send(state.owner, {:snakepit_binding_event, state.ref, {:session_lost, state.fence}})
    state
  end
  @impl true
  def terminate(_, state), do: Carrier.retire(state.module, state.carrier)
end
