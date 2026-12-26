defmodule Snakepit.GRPC.Session do
  @moduledoc """
  One effect process owns an authenticated guest session and its channel.

  It monitors the owning endpoint and renews the monotonic guest lease while
  invocation tasks use the channel independently. Losing this process never
  transfers a session to another owner; the guest's bounded lease still applies.
  """
  use GenServer
  alias Snakepit.Channel.Endpoint.Stub
  alias Snakepit.Core.{Contract, Error}
  alias Snakepit.GRPC.{Codec, Config}

  def start(owner, options, launch_secret \\ nil) do
    with {:ok, config} <- Config.validate(options) do
      GenServer.start(__MODULE__, {owner, config, launch_secret},
        timeout: 2 * config.connect_timeout_ms + 1000
      )
    end
  catch
    :exit, _ -> {:error, Error.new(:connect_failed, "Channel session could not start")}
  end

  def hello(session), do: GenServer.call(session, :hello, 1000)
  def checkout(session, timeout), do: GenServer.call(session, :checkout, timeout)
  def lost(session), do: GenServer.cast(session, :lost)

  def close(session) do
    GenServer.call(session, :close, 7000)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init({owner, config, launch_secret}) do
    owner_monitor = Process.monitor(owner)
    connect_deadline = now() + config.connect_timeout_ms

    with {:ok, metadata} <- Config.credentials(config),
         {:ok, channel} <- connect_ready(config, connect_deadline) do
      body = %{
        "client_id" => Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false),
        "worker_id" => config.worker_id,
        "session_ttl_ms" => config.session_ttl_ms,
        "max_frame_bytes" => config.max_frame_bytes,
        "body_contract" => "snakepit.body/3"
      }

      body =
        if launch_secret, do: Map.put(body, "launch_challenge", body["client_id"]), else: body

      result =
        handshake(body, config, channel, metadata, launch_secret, connect_deadline)

      case result do
        {:ok, hello, session_id, started} ->
          timer = Process.send_after(self(), :renew, div(config.session_ttl_ms, 3))

          fence = %{
            "worker_id" => hello.worker_id,
            "incarnation_id" => hello.incarnation_id,
            "session_id" => session_id
          }

          {:ok,
           %{
             owner: owner,
             owner_monitor: owner_monitor,
             config: config,
             channel: channel,
             metadata: metadata,
             hello:
               Map.merge(hello, %{
                 session_id: session_id,
                 binding_ref: self(),
                 event_source: self(),
                 protocol_version: 1,
                 launch_verified: not is_nil(launch_secret)
               }),
             fence: fence,
             expires_at: started + config.session_ttl_ms,
             timer: timer,
             expiry_timer:
               Process.send_after(
                 self(),
                 {:lease_expired, started + config.session_ttl_ms},
                 max(0, started + config.session_ttl_ms - now())
               ),
             renewal: nil,
             renewal_sequence: 0,
             lost: false
           }}

        _ ->
          disconnect_channel(channel)
          {:stop, Error.new(:handshake_failed, "Authenticated guest handshake failed")}
      end
    else
      {:error, %Error{} = error} -> {:stop, error}
    end
  end

  defp handshake(body, config, channel, metadata, launch_secret, connect_deadline) do
    with {:ok, frame} <- Codec.frame(body, config.max_frame_bytes),
         {:ok, reply, started} <-
           hello_ready(
             fn timeout -> rpc(:hello, channel, frame, metadata, timeout) end,
             now(),
             connect_deadline
           ),
         {:ok, decoded} <- Codec.unframe(reply, config.max_frame_bytes),
         :ok <- verify_launch(decoded, body, launch_secret),
         {:ok, hello, session_id} <-
           Codec.hello(
             Map.delete(decoded, "launch_proof"),
             config.worker_id,
             config.session_ttl_ms,
             config.max_frame_bytes
           ),
         true <- now() < started + config.session_ttl_ms do
      {:ok, hello, session_id, started}
    end
  end

  @impl true
  def handle_call(:hello, _from, state), do: {:reply, {:ok, state.hello}, state}

  def handle_call(:checkout, _from, state) do
    if not state.lost and now() < state.expires_at and
         Config.transport_limit(state.config.max_frame_bytes) == :ok do
      lease =
        Map.take(state, [:channel, :metadata, :fence, :hello, :expires_at])
        |> Map.put(:max_frame_bytes, state.config.max_frame_bytes)

      {:reply, {:ok, lease}, state}
    else
      {:reply, {:error, Error.new(:session_lost, "Guest session is unavailable")}, lose(state)}
    end
  end

  def handle_call(:close, _from, state) do
    {:stop, :normal, :ok, close_state(state)}
  end

  @impl true
  def handle_cast(:lost, state), do: {:noreply, lose(state)}

  @impl true
  def handle_info(:renew, %{lost: true} = state), do: {:noreply, state}

  def handle_info(:renew, %{renewal: renewal} = state) when not is_nil(renewal),
    do: {:noreply, state}

  def handle_info(:renew, state) do
    started = now()
    timeout = min(min(div(state.config.session_ttl_ms, 3), 1000), state.expires_at - started)

    if timeout > 0 do
      token = make_ref()
      owner = self()

      {pid, monitor} =
        spawn_monitor(fn -> send(owner, {:renewed, token, renew(state, timeout)}) end)

      renewal = %{
        token: token,
        pid: pid,
        monitor: monitor,
        started: started,
        fence: state.fence,
        sequence: state.renewal_sequence + 1
      }

      {:noreply, %{state | renewal: renewal, renewal_sequence: renewal.sequence, timer: nil}}
    else
      {:noreply, lose(state)}
    end
  end

  def handle_info({:renewed, token, result}, %{renewal: %{token: token} = renewal} = state) do
    Process.demonitor(renewal.monitor, [:flush])
    next = %{state | renewal: nil}

    if result == :ok and not state.lost and now() < state.expires_at and
         renewal.fence == state.fence do
      Process.cancel_timer(state.expiry_timer)
      expires = renewal.started + state.config.session_ttl_ms
      timer = Process.send_after(self(), :renew, div(max(0, expires - now()), 3))

      expiry_timer =
        Process.send_after(self(), {:lease_expired, expires}, max(0, expires - now()))

      {:noreply, %{next | expires_at: expires, timer: timer, expiry_timer: expiry_timer}}
    else
      {:noreply, lose(next)}
    end
  end

  def handle_info({:lease_expired, expires}, %{expires_at: expires} = state),
    do: {:noreply, lose(state)}

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, %{owner_monitor: monitor} = state),
    do: {:stop, :normal, lose(state)}

  def handle_info(
        {:DOWN, monitor, :process, _pid, _reason},
        %{renewal: %{monitor: monitor}} = state
      ),
      do: {:noreply, lose(%{state | renewal: nil})}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    cancel_maintenance(state)
    disconnect_channel(state.channel)
    :ok
  end

  @impl true
  def format_status(status), do: Map.put(status, :state, :redacted_channel_session)

  def rpc(method, channel, frame, metadata, timeout) do
    safe(fn ->
      apply(Stub, method, [
        channel,
        frame,
        [metadata: metadata, timeout: timeout, accepted_compressors: []]
      ])
    end)
  end

  defp renew(state, timeout) do
    with :ok <- Config.transport_limit(state.config.max_frame_bytes),
         {:ok, frame} <- Codec.frame(state.fence, state.config.max_frame_bytes),
         {:ok, reply} <- rpc(:renew, state.channel, frame, state.metadata, timeout),
         {:ok, body} <- Codec.unframe(reply, state.config.max_frame_bytes),
         :ok <- Codec.fence(body, state.fence),
         true <- Codec.keys?(body, ~w(worker_id incarnation_id session_id lease_ms)),
         true <- body["lease_ms"] === state.config.session_ttl_ms do
      :ok
    else
      _ -> :error
    end
  end

  defp verify_launch(body, _request, nil) do
    if Map.has_key?(body, "launch_proof"), do: :error, else: :ok
  end

  defp verify_launch(body, request, secret) do
    fields = [
      request["launch_challenge"],
      body["worker_id"],
      body["incarnation_id"],
      body["session_id"]
    ]

    # Length-prefix each field to make the authenticated identity tuple unambiguous.
    if Enum.all?(fields, &Contract.id?/1) do
      data = Enum.map(fields, fn field -> [<<byte_size(field)::32>>, field] end)
      expected = :crypto.mac(:hmac, :sha256, secret, data) |> Base.encode16(case: :lower)
      supplied = body["launch_proof"]

      if is_binary(supplied) and byte_size(supplied) == byte_size(expected) and
           :crypto.hash_equals(expected, supplied), do: :ok, else: :error
    else
      :error
    end
  end

  defp connect_ready(config, deadline) do
    remaining = deadline - now()

    if remaining > 0 do
      attempt = %{config | connect_timeout_ms: min(remaining, 1000)}

      result =
        safe(fn -> GRPC.Stub.connect(attempt.endpoint, Config.connect_options(attempt)) end)

      case result do
        {:ok, channel} ->
          {:ok, channel}

        _ ->
          pause(deadline)
          connect_ready(config, deadline)
      end
    else
      {:error,
       Error.new(:connect_timeout, "Guest did not become ready within the connection budget")}
    end
  end

  @doc false
  def hello_ready(call, started, deadline) do
    remaining = deadline - now()

    if remaining > 0 do
      case call.(min(remaining, 1000)) do
        {:ok, reply} ->
          {:ok, reply, started}

        {:error, %GRPC.RPCError{status: status}}
        when status in [4, 14, :unavailable, :deadline_exceeded] ->
          # The call retains one claim nonce. Its duplicate returns the original
          # live lease, so every retry retains the first send's expiry origin.
          # Authentication/conflict/fence failures are final.
          pause(deadline)
          hello_ready(call, started, deadline)

        error ->
          error
      end
    else
      {:error, Error.new(:connect_timeout, "Guest handshake exceeded the connection budget")}
    end
  end

  defp pause(deadline) do
    remaining = deadline - now()
    if remaining > 0, do: Process.sleep(min(50, remaining))
  end

  defp lose(%{lost: true} = state), do: state

  defp lose(state) do
    next = cancel_maintenance(state)
    send(state.owner, {:snakepit_binding_event, self(), {:session_lost, state.fence}})
    channel = next.channel
    spawn(fn -> disconnect_channel(channel) end)
    %{next | lost: true, channel: nil, metadata: %{}, timer: nil, expiry_timer: nil}
  end

  defp cancel_maintenance(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    if state.expiry_timer, do: Process.cancel_timer(state.expiry_timer)

    if state.renewal do
      Process.demonitor(state.renewal.monitor, [:flush])
      Process.exit(state.renewal.pid, :kill)
    end

    %{state | timer: nil, expiry_timer: nil, renewal: nil}
  end

  defp close_state(state) do
    next = cancel_maintenance(state)

    if next.channel do
      spawn(fn ->
        close_lease(next)

        disconnect_channel(next.channel)
      end)
    end

    %{next | lost: true, channel: nil, metadata: %{}}
  end

  defp close_lease(next) do
    if not next.lost do
      with {:ok, frame} <- Codec.frame(next.fence, next.config.max_frame_bytes) do
        rpc(
          :close,
          next.channel,
          frame,
          next.metadata,
          min(1000, div(next.config.session_ttl_ms, 3))
        )
      end
    end
  end

  defp disconnect_channel(nil), do: :ok

  defp disconnect_channel(channel) do
    # grpc's disconnect uses a bounded GenServer.call (5 seconds). It closes
    # this anonymous connection and never kills an operating-system process.
    safe(fn -> GRPC.Stub.disconnect(channel) end)
    :ok
  end

  defp safe(fun) do
    fun.()
  rescue
    _ -> {:error, Error.new(:transport_error, "gRPC operation failed")}
  catch
    _, _ -> {:error, Error.new(:transport_error, "gRPC operation failed")}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
