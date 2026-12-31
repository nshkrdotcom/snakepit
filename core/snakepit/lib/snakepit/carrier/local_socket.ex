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
  def open(:abstract, context) when is_map(context) do
    bootstrap = generate_bootstrap()
    <<name::binary-size(16), _::binary>> = bootstrap
    addr = %{family: :local, path: <<0, "snakepit-", Base.encode16(name, case: :lower)::binary>>}
    with true <- available?() and context.deadline > now_ms(),
         {:ok, listener} <- :socket.open(:local, :stream, :default) do
      case bind_and_listen(listener, addr) do
        :ok -> reserve_owner(listener, bootstrap, context.deadline)
        _ -> safe_close(listener); {:error, :local_channel_unavailable}
      end
    else _ -> {:error, :local_channel_unavailable} end
  end
  def open(_, _), do: {:error, :local_channel_unavailable}

  defp reserve_owner(listener, bootstrap, deadline) do
    guest = self()
    result = try do
      ref = make_ref()
      gate = :atomics.new(1, signed: false)
      euid = current_euid()
      {:ok, spawn_monitor(fn -> run_owner(guest, ref, gate, euid, bootstrap, deadline) end), ref, gate}
    rescue _ -> :failed
    catch _, _ -> :failed end
    case result do
      {:ok, {owner, monitor}, ref, gate} -> transfer_owner(listener, bootstrap, deadline, ref, gate, owner, monitor)
      _ -> safe_close(listener); {:error, :local_channel_unavailable}
    end
  end

  defp transfer_owner(listener, bootstrap, deadline, ref, gate, owner, monitor) do
    transfer = try do
      :socket.setopt(listener, :otp, :controlling_process, owner)
    rescue _ -> :failed
    catch _, _ -> :failed end
    if transfer == :ok do
      send(owner, {:reserved, ref, listener})
      {:ok, %{owner: owner, ref: ref, monitor: monitor, gate: gate, bound: false,
        deadline: deadline}, {:inherited_bootstrap, %{local_bootstrap: bootstrap}}}
    else
      # A child already exists even when transfer raises. The charged caller
      # closes the original listener and joins that exact child before return.
      try do safe_close(listener)
      after close(%{owner: owner, monitor: monitor}) end
      {:error, :local_channel_unavailable}
    end
  end

  @impl Snakepit.Carrier
  def bind(%{bound: false} = state, %{os_pid: pid, custody_ref: ref})
      when is_integer(pid) and pid in 1..2_147_483_647 and not is_nil(ref) do
    send(state.owner, {:bind, state.ref, pid})
    {:ok, %{state | bound: true}, %{custody_ref: ref, os_pid: pid, peer: :local_kernel}}
  end
  def bind(_, _), do: {:error, :invalid_acquired_peer}

  @impl Snakepit.Carrier
  def send_frame(%{owner: owner, ref: ref, bound: true} = state, frame)
      when is_pid(owner) and is_binary(frame) and byte_size(frame) in 1..@packet_limit do
    cond do
      not Process.alive?(owner) or now_ms() >= state.deadline -> {:lost, state}
      :atomics.compare_exchange(state.gate, 1, 0, 1) != :ok -> {:busy, state}
      true -> send(owner, {:send, ref, frame, state.deadline}); {:accepted, state}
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
  def close(%{owner: owner, monitor: old_monitor}) do
    Process.demonitor(old_monitor, [:flush])
    mon = Process.monitor(owner)
    send(owner, :close)
    receive do
      {:DOWN, ^mon, :process, ^owner, _} -> :ok
    end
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

  defp run_owner(guest, ref, gate, expected_euid, bootstrap, deadline) do
    mon = Process.monitor(guest)
    receive do
      {:reserved, ^ref, listener} ->
        try do
          receive do
            {:bind, ^ref, expected_pid} ->
              <<_name::binary-size(16), client_secret::binary-size(32), server_secret::binary-size(32)>> = bootstrap
              case accept_one(listener, mon, deadline) do
                {:ok, peer} ->
                  safe_close(listener)
                  try do
                    with :ok <- verify_peer_cred(peer, expected_pid, expected_euid),
                         {:ok, buf} <- handshake(peer, client_secret, server_secret, mon, deadline) do
                      send(guest, {:carrier_socket_frame, ref, "connected"})
                      idle_loop(peer, buf, guest, ref, mon, gate)
                    end
                  after safe_close(peer) end
                _ -> :ok
              end
            :close -> :ok
            {:DOWN, ^mon, :process, _, _} -> :ok
          after max(0, deadline - now_ms()) -> :ok end
        after safe_close(listener) end
      :close -> :ok
    after max(0, deadline - now_ms()) -> :ok end
  end

  defp bind_and_listen(listener, addr) do
    with :ok <- :socket.bind(listener, addr),
         :ok <- :socket.listen(listener, 1), do: :ok
  rescue _ -> {:error, :local_channel_unavailable}
  catch _, _ -> {:error, :local_channel_unavailable} end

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
  defp idle_loop(_peer, buf, _guest, _ref, _mon, _gate) when byte_size(buf) > 0, do: :ok

  defp idle_loop(peer, <<>>, guest, ref, mon, gate) do
    case :socket.recv(peer, 0, :nowait) do
      {:select, {:select_info, _, select_ref} = select_info} ->
        receive do
          {:send, ^ref, frame, deadline} ->
            case :socket.cancel(peer, select_info) do
              :ok ->
                handle_request(peer, frame, guest, ref, mon, gate, deadline)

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

  defp handle_request(peer, frame, guest, ref, mon, gate, deadline) do
    with :ok <- validate_physical_frame(frame),
         :ok <- send_all(peer, frame, mon, deadline),
         {:ok, <<size::32>>, buf1} <- recv_exact(peer, <<>>, 4, mon, deadline),
         true <- size in 5..@frame_limit,
         {:ok, body, rest} <- recv_exact(peer, buf1, size, mon, deadline) do
      :atomics.put(gate, 1, 0)
      send(guest, {:carrier_socket_frame, ref, <<size::32, body::binary>>})
      idle_loop(peer, rest, guest, ref, mon, gate)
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
    case if(now_ms() < deadline, do: :socket.send(peer, data, :nowait), else: {:error, :timeout}) do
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
    case if(now_ms() < deadline, do: :socket.recv(peer, max(1, needed - byte_size(acc)), :nowait), else: {:error, :timeout}) do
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
        timeout = max(0, deadline - now_ms())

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
    result = try do :socket.close(sock)
      rescue _ -> :unconfirmed
      catch _, _ -> :unconfirmed end
    case result do
      :ok -> :ok
      {:error, :closed} -> :ok
      _ ->
        # An exception is not native close evidence. This same owner and
        # original socket stay charged until an explicit cleanup retry proves
        # retirement; no parent-loss or timer path can manufacture completion.
        receive do
          :close -> safe_close(sock)
          {:close, _} -> safe_close(sock)
        end
    end
  end
end
