defmodule Snakepit.Carrier.LocalSocket do
  @moduledoc """
  Linux-native `Snakepit.Carrier` using OTP `:socket` over an abstract-namespace
  `AF_UNIX` stream socket with kernel `SO_PEERCRED` (PID + effective UID) and
  32+32-byte mutual secret authentication.

  Eliminates the per-worker `snakepit-local` Rust relay process and Tokio runtime
  on Linux while preserving byte-for-byte wire compatibility with existing
  Python and Rust guests.
  """
  @behaviour Snakepit.Carrier

  @frame_limit 8_388_608
  @packet_limit @frame_limit + 4
  @progress_ms 60_000
  # Linux x86_64/arm64: SOL_SOCKET = 1, SO_PEERCRED = 17, struct ucred = {pid, uid, gid} (12 bytes)
  @sol_socket 1
  @so_peercred 17
  @ucred_size 12

  @doc "Return true when the current host supports Linux abstract AF_UNIX + SO_PEERCRED."
  def available? do
    :os.type() == {:unix, :linux} and
      supported_abi?(:erlang.system_info(:system_architecture)) and
      Code.ensure_loaded?(:socket) and
      function_exported?(:socket, :getopt_native, 3) and
      is_integer(current_euid())
  end

  @doc false
  def supported_abi?(arch),
    do: List.to_string(arch) |> String.starts_with?(["x86_64-", "aarch64-"])

  def valid_spec?(:abstract), do: available?()
  def valid_spec?(_), do: false

  @impl Snakepit.Carrier
  def open(:abstract, pid) when is_integer(pid) and pid in 1..2_147_483_647 do
    if available?() do
      guest = self()
      ref = make_ref()
      bootstrap = generate_bootstrap()
      euid = current_euid()

      setup = <<pid::32, bootstrap::binary>>
      {owner, monitor} = spawn_monitor(fn -> run_owner(guest, ref, euid, setup) end)
      {:ok, %{owner: owner, ref: ref, monitor: monitor}, bootstrap, pid}
    else
      {:error, :local_channel_unavailable}
    end
  end

  def open(_, _), do: {:error, :local_channel_unavailable}

  @impl Snakepit.Carrier
  def send_frame(%{owner: owner, ref: ref} = state, frame)
      when is_pid(owner) and is_binary(frame) and byte_size(frame) in 1..@packet_limit do
    if Process.alive?(owner) do
      send(owner, {:send, ref, frame})
      {:accepted, state}
    else
      {:lost, state}
    end
  end

  def send_frame(state, _), do: {:lost, state}

  @impl Snakepit.Carrier
  def handle_info(%{ref: ref} = state, {:carrier_socket_frame, ref, bytes})
      when is_binary(bytes),
      do: {:frame, bytes, state}

  def handle_info(%{monitor: mon, owner: owner} = state, {:DOWN, mon, :process, owner, _}),
    do: {:lost, state}

  def handle_info(_state, _message), do: :unmatched

  @impl Snakepit.Carrier
  def close(%{owner: owner, monitor: mon}) do
    Process.demonitor(mon, [:flush])
    if is_pid(owner) and Process.alive?(owner), do: send(owner, :close)
    :ok
  end

  def close(_), do: :ok

  @impl Snakepit.Carrier
  def handle(%{owner: owner}), do: owner

  @doc false
  def current_euid do
    case File.read("/proc/self/status") do
      {:ok, content} ->
        case Regex.run(~r/^Uid:\s+\d+\s+(\d+)/m, content) do
          [_, euid] -> String.to_integer(euid)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp generate_bootstrap do
    bytes = :crypto.strong_rand_bytes(80)
    <<name::binary-size(16), _::binary>> = bytes
    if name == <<0::128>>, do: generate_bootstrap(), else: bytes
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # ---------------------------------------------------------------------------
  # Lightweight in-VM socket owner process (1 per local guest, 0 OS processes)
  # ---------------------------------------------------------------------------

  defp run_owner(guest, ref, expected_euid, setup) do
    mon = Process.monitor(guest)
    deadline = now_ms() + @progress_ms

    with {:ok, ^setup} <- await_setup(ref, mon, deadline),
         <<expected_pid::32, name_bytes::binary-size(16), client_secret::binary-size(32),
           server_secret::binary-size(32)>> <- setup,
         true <- expected_pid > 0 and name_bytes != <<0::128>>,
         addr = %{
           family: :local,
           path: <<0, "snakepit-", Base.encode16(name_bytes, case: :lower)::binary>>
         },
         {:ok, listener} <- :socket.open(:local, :stream, :default),
         :ok <- bind_and_listen(listener, addr) do
      send(guest, {:carrier_socket_frame, ref, "bound"})

      case accept_one(listener, mon, now_ms() + @progress_ms) do
        {:ok, peer} ->
          safe_close(listener)

          try do
            with :ok <- verify_peer_cred(peer, expected_pid, expected_euid),
                 {:ok, buf} <-
                   handshake(peer, client_secret, server_secret, mon, now_ms() + @progress_ms) do
              send(guest, {:carrier_socket_frame, ref, "connected"})
              idle_loop(peer, buf, guest, ref, mon)
            end
          after
            safe_close(peer)
          end

        _ ->
          safe_close(listener)
      end
    end
  end

  defp bind_and_listen(listener, addr) do
    with :ok <- :socket.bind(listener, addr),
         :ok <- :socket.listen(listener, 1) do
      :ok
    else
      err ->
        safe_close(listener)
        err
    end
  end

  defp await_setup(ref, mon, deadline) do
    timeout = max(0, deadline - now_ms())

    receive do
      {:send, ^ref, setup} when is_binary(setup) and byte_size(setup) == 84 ->
        {:ok, setup}

      {:send, ^ref, _} ->
        :error

      :close ->
        :closed

      {:DOWN, ^mon, :process, _, _} ->
        :closed
    after
      timeout -> :timeout
    end
  end

  defp accept_one(listener, mon, deadline) do
    case :socket.accept(listener, :nowait) do
      {:ok, peer} ->
        {:ok, peer}

      {:select, {:select_info, _, select_ref} = select_info} ->
        timeout = max(0, deadline - now_ms())

        receive do
          {:"$socket", ^listener, :select, ^select_ref} ->
            accept_one(listener, mon, deadline)

          :close ->
            :socket.cancel(listener, select_info)
            :closed

          {:DOWN, ^mon, :process, _, _} ->
            :socket.cancel(listener, select_info)
            :closed
        after
          timeout ->
            :socket.cancel(listener, select_info)
            :timeout
        end

      {:error, _} ->
        :error
    end
  end

  defp verify_peer_cred(peer, expected_pid, expected_euid) do
    case :socket.getopt_native(peer, {@sol_socket, @so_peercred}, @ucred_size) do
      {:ok,
       <<peer_pid::native-signed-32, peer_uid::native-unsigned-32, _gid::native-unsigned-32>>}
      when peer_pid == expected_pid and peer_uid == expected_euid ->
        :ok

      _ ->
        :error
    end
  end

  defp handshake(peer, client_secret, server_secret, mon, deadline) do
    with {:ok, proof, rest} <- recv_exact(peer, <<>>, 32, mon, deadline),
         true <- :crypto.hash_equals(proof, client_secret),
         :ok <- send_all(peer, server_secret, mon, deadline) do
      {:ok, rest}
    else
      _ -> :error
    end
  end

  # While idle (no in-flight RPC), arm a non-blocking recv so EOF or any
  # unsolicited byte from a serial guest terminates the binding immediately.
  defp idle_loop(_peer, buf, _guest, _ref, _mon) when byte_size(buf) > 0, do: :ok

  defp idle_loop(peer, <<>>, guest, ref, mon) do
    case :socket.recv(peer, 0, :nowait) do
      {:select, {:select_info, _, select_ref} = select_info} ->
        receive do
          {:send, ^ref, frame} ->
            case :socket.cancel(peer, select_info) do
              :ok ->
                handle_request(peer, frame, guest, ref, mon)

              {:error, _} ->
                # Socket became readable (EOF or unsolicited byte) before cancel.
                :ok
            end

          {:"$socket", ^peer, :select, ^select_ref} ->
            # Peer sent unsolicited bytes or closed while idle.
            :ok

          :close ->
            :socket.cancel(peer, select_info)
            :ok

          {:DOWN, ^mon, :process, _, _} ->
            :socket.cancel(peer, select_info)
            :ok
        end

      # Any immediate data or EOF/error while idle ends this binding.
      _ ->
        :ok
    end
  end

  defp handle_request(peer, frame, guest, ref, mon) do
    with :ok <- validate_physical_frame(frame),
         :ok <- send_all(peer, frame, mon, now_ms() + @progress_ms),
         {:ok, <<size::32>>, buf1} <- recv_exact(peer, <<>>, 4, mon, :infinity),
         true <- size in 5..@frame_limit,
         {:ok, body, rest} <- recv_exact(peer, buf1, size, mon, :infinity) do
      send(guest, {:carrier_socket_frame, ref, <<size::32, body::binary>>})
      idle_loop(peer, rest, guest, ref, mon)
    else
      _ -> :ok
    end
  end

  defp validate_physical_frame(<<size::32, _::binary>> = frame) do
    len = byte_size(frame)

    if len in 9..@packet_limit and size in 5..@frame_limit and size + 4 == len,
      do: :ok,
      else: :error
  end

  defp validate_physical_frame(_), do: :error

  defp send_all(_peer, <<>>, _mon, _deadline), do: :ok

  defp send_all(peer, data, mon, deadline) do
    case :socket.send(peer, data, :nowait) do
      :ok ->
        :ok

      {:ok, rest} ->
        send_all(peer, rest, mon, deadline)

      {:select, {{:select_info, _, select_ref} = select_info, rest}} ->
        await_write_select(peer, select_info, select_ref, rest, mon, deadline)

      {:select, {:select_info, _, select_ref} = select_info} ->
        await_write_select(peer, select_info, select_ref, data, mon, deadline)

      {:error, _} ->
        :error
    end
  end

  defp await_write_select(peer, select_info, select_ref, rest, mon, deadline) do
    timeout = max(0, deadline - now_ms())

    receive do
      {:"$socket", ^peer, :select, ^select_ref} ->
        send_all(peer, rest, mon, deadline)

      :close ->
        :socket.cancel(peer, select_info)
        :closed

      {:DOWN, ^mon, :process, _, _} ->
        :socket.cancel(peer, select_info)
        :closed
    after
      timeout ->
        :socket.cancel(peer, select_info)
        :timeout
    end
  end

  defp recv_exact(_peer, buf, needed, _mon, _deadline) when byte_size(buf) >= needed do
    <<exact::binary-size(^needed), rest::binary>> = buf
    {:ok, exact, rest}
  end

  defp recv_exact(peer, buf, needed, mon, deadline) do
    recv_loop(peer, buf, needed, mon, deadline)
  end

  # Append to one binary so many short reads cannot retain a list cell and
  # a separate binary for every byte of a legal frame.
  defp recv_loop(peer, acc, needed, mon, deadline) do
    case :socket.recv(peer, 0, :nowait) do
      {:ok, <<>>} ->
        :eof

      {:ok, chunk} ->
        all = <<acc::binary, chunk::binary>>

        if byte_size(all) >= needed do
          <<exact::binary-size(^needed), rest::binary>> = all
          {:ok, exact, rest}
        else
          recv_loop(peer, all, needed, mon, deadline)
        end

      {:select, {:select_info, _, select_ref} = select_info} ->
        timeout = if deadline == :infinity, do: :infinity, else: max(0, deadline - now_ms())

        receive do
          {:"$socket", ^peer, :select, ^select_ref} ->
            recv_loop(peer, acc, needed, mon, deadline)

          :close ->
            :socket.cancel(peer, select_info)
            :closed

          {:DOWN, ^mon, :process, _, _} ->
            :socket.cancel(peer, select_info)
            :closed
        after
          timeout ->
            :socket.cancel(peer, select_info)
            :timeout
        end

      {:error, _} ->
        :error
    end
  end

  defp safe_close(sock) do
    :socket.close(sock)
  rescue
    _ -> :ok
  end
end
