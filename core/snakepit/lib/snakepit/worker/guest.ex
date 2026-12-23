defmodule Snakepit.Worker.Guest do
  @moduledoc "One serial endpoint for linked and leased guests over inherited streams or local IPC."
  use GenServer
  @behaviour Snakepit.Core.Executor
  alias Snakepit.Core.{Error, GuestMessage, Invocation, Outcome, PG2, Request, Target}

  alias Snakepit.Core.{Operation, Scope, Handle}
  alias Snakepit.Core.Authority
  alias Snakepit.Worker.Publication
  alias Snakepit.Inbox
  @required ~w(copied scoped_buffer serial)
  defp now, do: System.monotonic_time(:millisecond)
  defp id(n \\ 16), do: Base.encode16(:crypto.strong_rand_bytes(n), case: :lower)
  def start_link(profile, adapter), do: GenServer.start_link(__MODULE__, {profile, adapter})
  def await_ready(pid, timeout), do: observe(pid, :ready, timeout)
  def context(pid), do: observe(pid, :context, 5000)
  def member(pid), do: observe(pid, :member, 5000)
  def stop(pid), do: observe(pid, :stop, 10000)

  defp observe(pid, op, timeout) do
    GenServer.call(pid, op, timeout)
  catch
    :exit, _ -> {:error, Error.new(:unavailable)}
  end

  @impl Snakepit.Core.Executor
  def invoke(target, %Request{operation: %Invocation{}, requirements: nil} = r, opts),
    do: offer(target, r, opts)

  def invoke(_, r, _), do: Outcome.rejected(r, :unsupported)

  @impl Snakepit.Core.Executor
  def open_scope(target, owner, opts) do
    if opts[:requirements],
      do: {:error, Error.new(:unsupported)},
      else: open_local(target, owner, opts)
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

    with :ok <- Request.validate(r), true <- valid_ids?(r) do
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
            {^token, result} -> Publication.accept(result)
            {:DOWN, ^token, _, _, _} -> Outcome.unknown(r, :endpoint_lost)
          after
            max(0, at - now()) -> Outcome.unknown(r, :deadline)
          end
        else
          Outcome.rejected(r, :busy)
        end
      after
        Process.demonitor(token, [:flush])
      end
    else
      false -> Outcome.rejected(r, :invalid_correlation)
      {:error, e} -> Outcome.rejected(r, e)
    end
  end

  defp valid_ids?(r) do
    Enum.all?(
      [{r.request_id, 32}, {r.attempt_id, 32}, {r.trace.trace_id, 32}, {r.trace.span_id, 16}] ++
        if(r.trace.parent_span_id, do: [{r.trace.parent_span_id, 16}], else: []),
      fn {v, n} ->
        byte_size(v) == n and v != String.duplicate("0", n) and Regex.match?(~r/^[a-f0-9]+$/, v)
      end
    )
  end

  @impl GenServer
  def init({p, a}) do
    sid = :crypto.strong_rand_bytes(16)
    generation = make_ref()
    at = now() + 10000
    target = %Target{authority_id: id(), selector: {:worker, p.id}}

    s = %{
      profile: p,
      adapter: a,
      local: nil,
      table: Inbox.new(1),
      reservation: nil,
      target: target,
      sid: sid,
      scope: nil,
      owner: nil,
      handles: %{},
      phase: :starting,
      ref: nil,
      sub: nil,
      lease: nil,
      refreshing: nil,
      notice: nil,
      final: nil,
      monitor: nil,
      at: at,
      waiting: [],
      stop: nil,
      session: nil,
      active: nil,
      caller_monitor: nil,
      trace: nil,
      packet: nil,
      sent_at: nil,
      offset: 0,
      output: "",
      input: "",
      stdout: 0,
      stderr: 0,
      reading: MapSet.new(),
      available: %{stdout: 0, stderr: 0},
      generation: generation,
      timer: Process.send_after(self(), {:expiry, generation}, 10000)
    }

    {:ok, s, {:continue, :acquire}}
  end

  @impl true
  def handle_continue(:write, %{active: {token, r, _, pid, _}} = s) do
    if now() >= s.at or not live?(s) or not Process.alive?(pid) do
      Process.cancel_timer(s.timer)
      next = finish(s, token, Outcome.rejected(r, :not_dispatched))
      {:noreply, %{next | packet: nil, output: "", active: nil, timer: nil, at: nil, trace: nil}}
    else
      {:noreply, write(s)}
    end
  catch
    :throw, :lost -> fail(s)
  end

  def handle_continue(:acquire, %{profile: p, sid: sid, at: at} = s) do
    provider = p.provider

    case provider.start(Map.put(p, :session, sid), at) do
      {:pending, t, step} -> {:noreply, %{s | sub: {t, step}}}
      {:ok, ticket} -> {:noreply, %{s | sub: ticket}}
      _ -> fail(s)
    end
  end

  @impl GenServer
  def handle_call(:ready, _, %{phase: :ready} = s), do: {:reply, :ok, s}

  def handle_call(:ready, from, %{phase: :starting, waiting: w} = s) when length(w) < 16,
    do: {:noreply, %{s | waiting: [from | w]}}

  def handle_call(:member, _, %{phase: :ready} = s) do
    catalog = s.profile.catalog

    facts = %Snakepit.Core.Eligibility{
      authority_id: s.target.authority_id,
      worker_id: s.profile.id,
      readiness: :workload_ready,
      admission: :available,
      catalog_id: catalog.id
    }

    member = %{
      target: s.target,
      executor: __MODULE__,
      pid: self(),
      eligibility: facts,
      refs: MapSet.new(Map.keys(catalog.entries)),
      inbox: s.table
    }

    {:reply, {:ok, member}, s}
  end

  def handle_call(:context, _, %{phase: :ready} = s),
    do: {:reply, {:ok, s.target, [gate: {self(), s.table, s.target}]}, s}

  # The lane itself fences a staged resource. Only the original owner can
  # acknowledge it, under the same timer and monitor as the call.
  def handle_call(
        {:confirm_publication, token},
        {pid, _},
        %{phase: :ready, active: {token, _, :publication, pid, _}} = s
      ) do
    if Authority.confirm?(now(), s.at, live?(s), Process.alive?(pid)) do
      {:reply, :ok, complete(s)}
    else
      {:reply, :expired, retire(s)}
    end
  catch
    :throw, :lost -> {:stop, :normal, :expired, s}
  end

  def handle_call(:stop, from, %{phase: :starting, ref: nil, stop: nil} = s) do
    {:noreply, %{s | stop: from, phase: :closing}}
  end

  def handle_call(:stop, from, %{phase: :closing, stop: nil} = s),
    do: {:noreply, %{s | stop: from}}

  def handle_call(:stop, from, %{ref: ref, stop: nil} = s) when not is_nil(ref) do
    next = %{s | phase: :closing, stop: from}

    if s.active == nil and s.phase == :ready and s.packet == nil and s.refreshing == nil do
      {:noreply, dispatch(expire(next, now() + 8000), "close", s.session)}
    else
      {:noreply, retire(next)}
    end
  catch
    :throw, :lost -> {:stop, :normal, {:error, Error.new(:cleanup_unconfirmed)}, s}
  end

  def handle_call(_, _, s), do: {:reply, {:error, Error.new(:unavailable)}, s}

  @impl GenServer
  def handle_info(msg, s) do
    case event(msg, s) do
      {:dispatch, next} ->
        {:noreply, next, {:continue, :write}}

      {:done, proof} ->
        if s.stop, do: GenServer.reply(s.stop, {:ok, proof})
        {:stop, :normal, s}

      next ->
        {:noreply, next}
    end
  rescue
    _ -> fail(s)
  catch
    :throw, :lost -> fail(s)
  end

  @impl true
  def terminate(_, %{ref: nil}), do: :ok
  def terminate(_, s), do: s.adapter.unbind(s.ref)

  defp fail(s) do
    for from <- s.waiting, do: GenServer.reply(from, {:error, Error.new(:startup_failed)})
    if s.stop, do: GenServer.reply(s.stop, {:error, Error.new(:cleanup_unconfirmed)})

    if s.active do
      {token, r, _, _, _} = s.active

      receipt =
        Outcome.unknown(r, :endpoint_lost, %{"session_id" => Base.encode16(s.sid, case: :lower)})

      send(token, {token, %{receipt | resource_safety: :quarantine}})
    end

    # A broken guest channel need not mean loss of the custody binding.
    # Reclaim through that same binding before dropping the endpoint.
    if s.ref && s.phase != :closing do
      {:noreply, retire(%{s | active: nil, waiting: [], packet: nil})}
    else
      {:stop, :normal, s}
    end
  catch
    :throw, :lost -> {:stop, :normal, s}
  end

  # Once closing, never advance a pending Independent bootstrap. Any
  # issued prepare still belongs to the durable intent until reconciliation.
  defp event({:sub_reply, t, _}, %{sub: {t, {:plan, _}}, phase: :closing} = s) do
    for from <- s.waiting, do: GenServer.reply(from, {:error, Error.new(:startup_cancelled)})
    {:done, %{cleanup: :not_started}}
  end

  defp event({:sub_reply, t, _}, %{sub: {t, _}, phase: :closing}), do: throw(:lost)

  defp event({:sub_reply, t, result}, %{sub: {t, step}} = s) do
    sent = now()

    case s.profile.provider.advance(step, result, s.at) do
      {:pending, next, step} -> %{s | sub: {next, step}}
      {:starting, b} -> %{s | ref: b, sub: nil, sent_at: sent}
      _ -> throw(:lost)
    end
  end

  defp event({:sub_reply, t, {:ok, h}}, %{sub: t, ref: nil} = s) when not is_nil(t) do
    {:ok, ref} = s.profile.provider.bind(h)
    next = %{s | ref: ref, sub: nil}
    if s.stop, do: issue(%{next | monitor: :retiring}, :kill), else: issue(next, :monitor)
  end

  defp event({:sub_reply, t, _}, %{sub: t, ref: nil}) when not is_nil(t), do: throw(:lost)

  defp event({:sub_reply, _, _} = msg, %{ref: ref} = s) when not is_nil(ref) do
    case s.adapter.receive_reply(ref, msg) do
      {:ok, tag, result, next} -> receive_result(tag, result, %{s | ref: next})
      :unmatched -> s
      {:lost, _, _} -> throw(:lost)
    end
  end

  # Subscription and credit replies can both follow their event. Consume
  # the single outstanding notice only once the ticket has retired.
  defp event({:sub, ref, sid, _, _} = msg, %{sid: sid, monitor: m, notice: nil} = s)
       when is_nil(m) or m == ref, do: %{s | notice: msg}

  defp event(
         {:sub, ref, sid, seq, %{snapshot: snap}},
         %{sid: sid, monitor: ref, notice: :ready} = s
       ) do
    true = snap.containment_actual == s.profile.containment and snap.freshness == :authoritative

    available =
      Map.new([:stdout, :stderr], fn ch ->
        {ch, String.to_integer(snap.streams[Atom.to_string(ch)]["next"])}
      end)

    s =
      %{s | available: available, notice: nil}
      |> issue({:ack_monitor, ref, seq})
      |> drain(:stderr)
      |> drain(:stdout)

    cond do
      s.phase == :starting and s.packet == nil ->
        case {Map.get(s.profile, :channel, :stdio), s.local} do
          {:stdio, _} -> hello(s)
          {{:local, path}, nil} -> %{s | local: Snakepit.Worker.Local.open(path, snap.pid)}
          _ -> s
        end

      snap.final != nil and s.phase != :closing ->
        throw(:lost)

      true ->
        s
    end
  end

  defp event({port, {:data, "bound"}}, %{local: {port, {:binding, data}}, phase: :starting} = s) do
    write(%{s | local: {port, :writing}, output: data})
  end

  defp event({port, {:data, "connected"}}, %{local: {port, stage}, phase: :starting} = s)
       when stage in [:writing, :sealed], do: local_ready(s, :connected)

  defp event({port, {:data, bytes}}, %{local: {port, :ready}, packet: packet} = s)
       when not is_nil(packet) do
    consume(s, <<byte_size(bytes)::32, bytes::binary>>)
  end

  defp event({port, _}, %{local: {port, _}, phase: :closing, packet: nil} = s), do: s
  defp event({port, _}, %{local: {port, _}, monitor: :retiring} = s), do: s
  defp event({port, _}, %{local: {port, _}}), do: throw(:lost)

  defp event(:refreshed, %{refreshing: {pid, token, r, at}, phase: :ready} = s) do
    claim(%{s | refreshing: nil}, pid, token, r, at, false)
  end

  defp event({:renew, seq}, %{phase: :ready, lease: %{seq: seq, pending: false} = lease} = s) do
    if now() >= lease.until, do: throw(:lost)
    # One conservative clock bound starts before the native grant. Never
    # extend admission from a PG receipt without the corresponding Sub receipt.
    issue(%{s | sent_at: now(), lease: %{lease | pending: true}}, {:renew, seq})
  end

  defp event({:lease_expired, seq}, %{phase: :ready, lease: %{seq: seq}}), do: throw(:lost)

  defp event({:inbox, 0, wake}, s) do
    case Inbox.take(s.table, 0, wake) do
      {pid, {:direct, token, r, at}} ->
        claim(s, pid, token, r, at)

      {pool, {:reserve, ticket, caller, key, deadline}} ->
        if s.phase == :ready and deadline > now() and Process.alive?(pool) and
             Process.alive?(caller) do
          grant = :erlang.alias([:reply])

          reservation = %{
            pool: pool,
            ticket: ticket,
            caller: caller,
            key: key,
            deadline: deadline,
            grant: grant,
            watch: Process.monitor(pool),
            timer: Process.send_after(self(), {:withdraw, grant}, max(0, deadline - now()))
          }

          next = %{s | reservation: reservation, caller_monitor: Process.monitor(caller)}

          send(
            pool,
            {:grant, ticket, self(),
             [gate: {self(), s.table, s.target}, reservation: {grant, deadline}]}
          )

          next
        else
          Inbox.release(elem(s.table, 0), 0)
          send(pool, {:disposition, ticket, self(), :deadline})
          s
        end

      nil ->
        s
    end
  end

  defp event({:claim, g, pid, token, r, at}, %{reservation: %{grant: g, caller: pid} = res} = s)
       when is_reference(g) do
    s = unwatch_grant(s)

    if at <= res.deadline and res.key == Request.checkout_key(r) and Process.alive?(res.pool) do
      claim(s, pid, token, r, at)
    else
      finish(s, token, Outcome.rejected(r, :invalid_reservation))
    end
  end

  defp event({:withdraw, g}, %{reservation: %{grant: g}} = s) when is_reference(g),
    do: withdraw(s)

  defp event(
         {:DOWN, ref, :process, _, _},
         %{reservation: %{grant: g, watch: watch}, caller_monitor: caller} = s
       )
       when is_reference(g) and ref in [watch, caller], do: withdraw(s)

  defp event({:DOWN, mon, :process, _, _}, %{caller_monitor: mon, phase: :ready} = s)
       when is_reference(mon), do: retire(%{s | active: nil, caller_monitor: nil})

  defp event({:DOWN, mon, :process, pid, _}, %{owner: {pid, mon}, phase: :ready}),
    do: throw(:lost)

  defp event({:DOWN, mon, :process, pid, _}, %{owner: {pid, mon}} = s), do: s

  defp event({:expiry, g}, %{generation: g, phase: :ready, active: {token, r, _, _, _}} = s) do
    send(token, {token, Outcome.unknown(r, :deadline)})
    retire(unwatch_caller(%{s | active: nil}))
  end

  defp event({:expiry, g}, %{generation: g, timer: timer}) when not is_nil(timer),
    do: throw(:lost)

  defp event({:DOWN, _, :process, _, _} = msg, %{ref: ref} = s) when not is_nil(ref) do
    case s.adapter.handle_down(ref, msg) do
      :unmatched -> s
      {:lost, _, _} -> throw(:lost)
    end
  end

  defp event(_, s), do: s

  defp hello(s) do
    dispatch(s, "hello", %{
      "client_id" => id(),
      "worker_id" => s.profile.id,
      "release_id" => s.profile.release,
      "deployment_sha256" => s.profile.digest,
      "authority_epoch" => id(),
      "domain_epoch" => id(),
      "session_ttl_ms" => s.profile.ttl,
      "max_frame_bytes" => 8_388_608,
      "required_capabilities" => @required,
      "session_lifetime" => if(s.profile.ttl, do: "lease", else: "linked")
    })
  end

  defp local_ready(%{local: {port, stage}} = s, event) do
    if {stage, event} in [{:connected, :sealed}, {:sealed, :connected}] do
      hello(%{s | local: {port, :ready}})
    else
      %{s | local: {port, event}}
    end
  end

  defp unwatch_grant(%{reservation: res} = s) do
    :erlang.unalias(res.grant)
    Process.cancel_timer(res.timer)
    Process.demonitor(res.watch, [:flush])
    put_in(s.reservation.grant, nil)
  end

  defp withdraw(s), do: s |> unwatch_grant() |> unwatch_caller() |> release_lane()

  defp release_lane(s) do
    Inbox.release(elem(s.table, 0), 0)
    if res = s.reservation, do: send(res.pool, {:disposition, res.ticket, self(), :resolved})
    %{s | reservation: nil}
  end

  defp claim(s, pid, token, r, at, refresh? \\ true) do
    with :ok <- lane_status(s),
         true <- s.phase == :ready and live?(s) and Process.alive?(pid) and at > now(),
         {:ok, prepared} <- prepare(s, r, pid),
         :ok <- Authority.grant(now(), at, s.lease),
         budget when budget > 0 <- at - now() do
      case encode(s.session, r, prepared.operation, budget) do
        {:ok, packet, bytes} ->
          next =
            expire(
              %{
                s
                | packet: packet,
                  output: bytes,
                  trace: %{
                    trace_id: Base.decode16!(r.trace.trace_id, case: :lower),
                    span_id: Base.decode16!(r.trace.span_id, case: :lower),
                    parent_span_id:
                      r.trace.parent_span_id &&
                        Base.decode16!(r.trace.parent_span_id, case: :lower)
                  },
                  caller_monitor: s.caller_monitor || Process.monitor(pid),
                  active: {token, r, prepared.definition, pid, prepared.operation}
              },
              at
            )

          {:dispatch, next}

        :error ->
          finish(s, token, Outcome.rejected(r, :encoding_failed))
      end
    else
      :refresh when refresh? ->
        waiting = %{
          s
          | refreshing: {pid, token, r, at},
            caller_monitor: s.caller_monitor || Process.monitor(pid)
        }

        if s.lease.pending, do: waiting, else: event({:renew, s.lease.seq}, waiting)

      :refresh ->
        finish(s, token, Outcome.rejected(r, :insufficient_lease))

      {:error, %Error{} = error} ->
        finish(s, token, Outcome.rejected(r, error))

      _ ->
        finish(s, token, Outcome.rejected(r, :admission_denied))
    end
  end

  # Idle maintenance may have sent its packet after an offer was posted.
  # Keep that one caller on the existing refresh path until the receipt.
  defp lane_status(%{phase: :ready, packet: %{"method" => "renew"}}), do: :refresh
  defp lane_status(%{packet: nil}), do: :ok
  defp lane_status(_), do: {:error, Error.new(:busy)}

  defp live?(%{lease: nil}), do: true
  defp live?(s), do: now() < s.lease.until

  defp arm(%{profile: %{ttl: nil}} = s), do: s

  defp arm(%{profile: %{ttl: ttl}} = s) do
    if s.lease, do: Process.cancel_timer(s.lease.expiry)
    seq = if s.lease, do: s.lease.seq + 1, else: 1
    hard = if s.lease, do: s.lease.hard, else: s.sent_at + s.profile.hard_ms
    until = min(hard, s.sent_at + ttl)
    left = until - now()
    if left <= 0, do: throw(:lost)
    Process.send_after(self(), {:renew, seq}, div(left, 3))
    expiry = Process.send_after(self(), {:lease_expired, seq}, left)

    %{
      s
      | lease: %{
          seq: seq,
          until: until,
          hard: hard,
          ttl: ttl,
          reserve: s.profile.reserve_ms,
          pending: false,
          expiry: expiry,
          due: false
        }
    }
  end

  defp renew(s) do
    dispatch(
      %{s | at: s.lease.until},
      "renew",
      Map.put(s.session, "renewal_seq", Integer.to_string(s.lease.seq))
    )
  end

  defp retire(s) do
    issue(
      expire(%{s | phase: :closing, monitor: :retiring, notice: nil, output: ""}, now() + 8000),
      :kill
    )
  end

  defp expire(s, at) do
    if s.timer, do: Process.cancel_timer(s.timer)
    g = make_ref()

    %{
      s
      | generation: g,
        timer: Process.send_after(self(), {:expiry, g}, max(0, at - now())),
        at: at
    }
  end

  defp issue(s, cmd) do
    deadline =
      case cmd do
        {:read, :stdout, _, _} when is_integer(s.at) -> s.at
        {:write, _, _} -> min(s.at, now() + 5000)
        _ -> now() + 5000
      end

    case s.adapter.submit(s.ref, cmd, deadline, s.trace) do
      {:ok, ref} ->
        %{s | ref: ref}

      {:error, :busy} when cmd == :status ->
        s

      _ ->
        throw(:lost)
    end
  end

  defp encode(session, request, operation, budget) do
    req = GuestMessage.invocation(request, operation, budget)
    packet = GuestMessage.request("invoke", id(), Map.put(session, "request", req))
    {:ok, packet, PG2.encode(packet)}
  rescue
    _ -> :error
  end

  defp dispatch(s, method, body) do
    packet = GuestMessage.request(method, id(), body)
    write(%{s | packet: packet, output: PG2.encode(packet)})
  end

  defp write(%{local: {port, :ready}, output: <<n::32, data::binary-size(n)>>} = s) do
    Snakepit.Worker.Local.send_frame(port, data)
    %{s | output: ""}
  end

  defp write(%{local: {_, stage}, output: ""} = s) when stage in [:writing, :connected],
    do: issue(s, :close_stdin)

  defp write(%{output: ""} = s), do: drain(s, :stdout)

  defp write(s) do
    n = min(byte_size(s.output), 65536)
    chunk = binary_part(s.output, 0, n)

    issue(
      s,
      {:write, chunk, [op_id: :crypto.strong_rand_bytes(16), expected_offset: s.offset]}
    )
  end

  defp drain(%{local: {_, _}} = s, :stdout) do
    if s.available.stdout > 0, do: throw(:lost)
    s
  end

  defp drain(%{output: bytes} = s, :stdout) when bytes != "", do: s

  defp drain(s, ch) do
    expect_reply = ch == :stdout and s.packet != nil and s.monitor != :retiring

    if (s.available[ch] > s[ch] or expect_reply) and not MapSet.member?(s.reading, ch) do
      issue(%{s | reading: MapSet.put(s.reading, ch)}, {:read, ch, s[ch], 131_072})
    else
      s
    end
  end

  defp consume(s, bytes) do
    case PG2.feed(s.input, bytes, linked: is_nil(s.profile.ttl), request: s.packet) do
      {:ok, [], rest} -> %{s | input: rest}
      {:ok, [reply], ""} -> terminal(%{s | input: ""}, GuestMessage.reply(reply, s.packet))
    end
  end

  defp consume_notice(%{monitor: :retiring} = s, _), do: s

  defp consume_notice(s, ref) do
    next = %{s | monitor: ref, notice: :ready}
    if s.notice, do: event(s.notice, next), else: next
  end

  defp receive_result(op, _, %{phase: :closing, monitor: :retiring} = s)
       when op in [:start, :reconcile_start, :monitor, :close_stdin] or
              elem(op, 0) in [:read, :ack, :ack_monitor, :write, :await_write],
       do: s

  defp receive_result(:start, {:error, _}, s), do: issue(s, :reconcile_start)

  defp receive_result(
         op,
         {:ok, %{phase: :running, containment_actual: scope, freshness: :authoritative}},
         %{profile: %{containment: scope}} = s
       )
       when op in [:start, :reconcile_start] do
    issue(s, :monitor)
  end

  defp receive_result({:renew, _}, _, %{phase: :closing} = s), do: s

  defp receive_result(
         {:renew, seq},
         {:ok, %{"remaining_ms" => ttl}},
         %{lease: %{seq: seq} = lease, profile: %{ttl: ttl}} = s
       ) do
    if not live?(s), do: throw(:lost)
    if s.active, do: %{s | lease: %{lease | due: true}}, else: renew(s)
  end

  defp receive_result(:monitor, {:ok, ref}, s), do: consume_notice(s, ref)
  defp receive_result({:ack_monitor, ref, _}, :ok, s), do: consume_notice(s, ref)

  defp receive_result(
         :status,
         {:ok, %{freshness: :authoritative, containment_actual: scope}},
         %{profile: %{containment: scope}} = s
       ),
       do: s

  # Sub has one native writer. Keep the interval until the OS write is
  # confirmed. Await the same operation on acceptance or a lost receipt.
  defp receive_result(
         tag,
         {:ok,
          %{op_id: id, input_offset: off, accepted_bytes: n, state: :written, written_bytes: n}},
         %{offset: off} = s
       )
       when tag in [{:write, id, off, n}, {:await_write, id}] and
              n == min(byte_size(s.output), 65536) do
    if now() >= s.at, do: throw(:lost)
    <<_::binary-size(^n), rest::binary>> = s.output
    write(%{s | output: rest, offset: off + n})
  end

  defp receive_result(
         {:write, id, off, n},
         {:ok, %{op_id: id, input_offset: off, accepted_bytes: n, state: :accepted}},
         %{offset: off} = s
       ),
       do: issue(s, {:await_write, id})

  defp receive_result({:write, id, off, _}, {:error, _}, %{offset: off} = s),
    do: issue(s, {:await_write, id})

  defp receive_result(
         {:read, ch, pos, _},
         {:ok, %{cursor: pos, next_cursor: n, gap: nil, data: bytes}},
         s
       )
       when n > pos and n - pos == byte_size(bytes) do
    s = Map.put(s, ch, n)

    accepted =
      if ch == :stdout do
        consume(s, bytes)
      else
        s
      end

    issue(accepted, {:ack, ch, n})
  end

  defp receive_result({:ack, ch, _}, :ok, s),
    do: drain(%{s | reading: MapSet.delete(s.reading, ch)}, ch)

  defp receive_result(:close_stdin, {:ok, _}, %{local: {_, _}, phase: :starting} = s),
    do: local_ready(s, :sealed)

  defp receive_result(:close_stdin, {:ok, _}, s), do: issue(s, {:wait, :final})
  # The root may already have exited. Only the final result establishes cleanup.
  defp receive_result(:kill, _, s), do: issue(s, {:wait, :final})

  defp receive_result(
         {:wait, :final},
         {:ok, %{cleanup: {:confirmed, scope}, containment_actual: scope} = result},
         %{profile: %{containment: scope}} = s
       ),
       do: retire_monitor(s, result)

  defp receive_result(:forget, :ok, s) do
    if s.profile.ttl, do: :ok = s.profile.provider.retire(s.profile, s.sid)
    if res = s.reservation, do: send(res.pool, {:disposition, res.ticket, self(), :retired})
    {:done, s.final}
  end

  defp receive_result({:demonitor, _}, :ok, s), do: finalize(s, s.final)
  defp receive_result(_, _, _), do: throw(:lost)

  defp retire_monitor(%{monitor: :retiring} = s, result), do: finalize(s, result)

  defp retire_monitor(s, result) do
    issue(%{s | final: result, monitor: :retiring, notice: nil}, {:demonitor, s.monitor})
  end

  defp finalize(s, result) do
    if s.profile.ttl, do: :ok = s.profile.provider.confirm(s.profile, s.sid, result)
    issue(%{s | final: result}, :forget)
  end

  defp terminal(%{phase: :starting} = s, body) do
    keys = ~w(worker_id authority_epoch domain_epoch incarnation_id session_id)

    true =
      map_size(body) == 11 and body["lease_ms"] == s.profile.ttl and
        body["session_lifetime"] == s.packet["body"]["session_lifetime"]

    true = body["capabilities"] == GuestMessage.value(Map.new(@required, &{&1, true}))
    session = Map.take(body, keys)
    true = map_size(session) == 5 and body["max_frame_bytes"] == 8_388_608

    true =
      Enum.all?(~w(worker_id authority_epoch domain_epoch), &(body[&1] == s.packet["body"][&1]))

    true =
      Enum.all?(~w(session_id incarnation_id), fn k ->
        Regex.match?(~r/^[a-f0-9]{32}$/, session[k]) and session[k] != String.duplicate("0", 32)
      end)

    Process.cancel_timer(s.timer)
    s = arm(s)
    for waiter <- s.waiting, do: GenServer.reply(waiter, :ok)
    %{s | phase: :ready, session: session, waiting: [], timer: nil, at: nil, packet: nil}
  end

  defp terminal(%{packet: %{"method" => "renew", "body" => request}} = s, body) do
    true = live?(s) and body == Map.put(request, "lease_ms", s.profile.ttl)
    next = arm(%{s | packet: nil, at: nil})
    if s.refreshing, do: send(self(), :refreshed)
    if s.lease.due, do: release_lane(next), else: next
  end

  defp terminal(%{phase: :closing, packet: %{"method" => "close"}} = s, body) do
    true = body == Map.put(s.session, "closing", true)
    # A full capture window can block EOF. Keep draining through final confirmation.
    issue(%{s | packet: nil}, if(s.local, do: {:wait, :final}, else: :close_stdin))
  end

  defp terminal(%{active: {token, r, d, pid, op}} = s, body) do
    true = Map.delete(body, "outcome") == s.session
    %Outcome{} = receipt = GuestMessage.settle(r, d, s.packet["body"]["request"], body["outcome"])

    if s.phase != :ready or now() >= s.at or not live?(s) do
      require Logger
      Logger.info("Late guest terminal attempt=#{r.attempt_id} status=#{receipt.status}")
      throw(:lost)
    end

    identity = %{worker_id: s.profile.id, incarnation_id: s.session["incarnation_id"]}
    outcome = Authority.resolve(Authority.dispatch(r), {:reply, receipt}, identity, now(), s.at)
    next = publish(s, pid, op, outcome)

    action =
      if op.namespace == "snakepit.resource" and op.name == "open_scope",
        do: :open_scope,
        else: :invoke

    if Authority.publication?(action, outcome) do
      send(
        token,
        {token,
         %Publication{
           deadline: s.at,
           endpoint: self(),
           token: token,
           owner: pid,
           result: outcome,
           failure: Outcome.unknown(r, :resource_delivery_unknown)
         }}
      )

      %{next | active: {token, r, :publication, pid, nil}, packet: nil}
    else
      send(token, {token, outcome})

      if outcome.resource_safety == :quarantine,
        do: retire(unwatch_caller(%{next | active: nil})),
        else: complete(next)
    end
  end

  defp complete(s) do
    s = unwatch_caller(s)
    Process.cancel_timer(s.timer)
    next = %{s | active: nil, trace: nil, packet: nil, timer: nil, at: nil}
    if s.lease && s.lease.due, do: renew(next), else: release_lane(next)
  end

  defp prepare(
         %{scope: nil} = s,
         %{scope: nil, operation: %Operation{name: "open_scope", payload: owner} = op},
         _
       ) do
    scope = %Scope{
      authority_id: s.target.authority_id,
      authority_epoch: s.session["authority_epoch"],
      domain_id: s.profile.id,
      domain_epoch: s.session["domain_epoch"],
      id: id(),
      owner_id: owner
    }

    with :ok <- Scope.validate(scope),
         do: {:ok, %{operation: %{op | payload: Scope.to_map(scope)}, definition: nil}}
  end

  defp prepare(s, %{scope: nil, operation: %Invocation{}} = r, _),
    do: Authority.prepare(s.profile.catalog, r, s.handles)

  defp prepare(%{scope: scope, owner: {pid, _}} = s, %{scope: scope, operation: op} = r, pid)
       when not is_nil(scope) do
    case op do
      %Operation{name: "release", payload: [%Handle{} = h]} ->
        if s.handles[h.id] == h, do: {:ok, %{operation: op, definition: nil}}

      %Operation{name: "close_scope"} ->
        {:ok, %{operation: op, definition: nil}}

      %Invocation{} ->
        Authority.prepare(s.profile.catalog, r, s.handles)

      _ ->
        :error
    end
  end

  defp prepare(_, _, _), do: :error

  defp publish(s, _, _, %{status: :unknown}), do: s

  defp publish(s, _, _, %{error: e}) when not is_nil(e), do: s

  defp publish(
         s,
         pid,
         %Operation{namespace: "snakepit.resource", name: "open_scope", payload: v},
         %{value: v}
       ) do
    true = Process.alive?(pid)
    {:ok, scope} = Scope.from_map(v)
    %{s | scope: scope, owner: {pid, Process.monitor(pid)}}
  end

  defp publish(s, _, %Operation{namespace: "snakepit.resource", name: "release", payload: [h]}, %{
         value: nil
       }),
       do: %{s | handles: Map.delete(s.handles, h.id)}

  defp publish(
         %{owner: {_, mon}} = s,
         _,
         %Operation{namespace: "snakepit.resource", name: "close_scope"},
         %{value: nil}
       ) do
    Process.demonitor(mon, [:flush])
    %{s | handles: %{}, scope: nil, owner: nil}
  end

  defp publish(_, _, %Operation{namespace: "snakepit.resource"}, _), do: throw(:lost)

  defp publish(s, pid, _, %{value: %Handle{} = h}) do
    true =
      Handle.valid_for?(h, s.scope) and Process.alive?(pid) and map_size(s.handles) < 32 and
        not Map.has_key?(s.handles, h.id)

    %{s | handles: Map.put(s.handles, h.id, h)}
  end

  defp publish(s, _, _, _), do: s

  defp unwatch_caller(%{caller_monitor: nil} = s), do: s

  defp unwatch_caller(s) do
    Process.demonitor(s.caller_monitor, [:flush])
    %{s | caller_monitor: nil}
  end

  defp finish(s, token, result) do
    s = release_lane(s)
    send(token, {token, result})
    unwatch_caller(s)
  end
end
