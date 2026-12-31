defmodule Snakepit.CarrierTest do
  use ExUnit.Case, async: true

  alias Snakepit.Carrier
  alias Snakepit.Carrier.{LocalPort, LocalSocket}
  alias Snakepit.Core.{Catalog, Definition, OperationRef}

  defmodule MockCarrier do
    @behaviour Snakepit.Carrier

    @impl true
    def open(observer, pid) when is_pid(observer) and is_integer(pid) and pid > 0 do
      bootstrap = :crypto.strong_rand_bytes(80)
      send(observer, {:mock_open, pid, bootstrap})
      {:ok, %{observer: observer, closed: false}, bootstrap, pid}
    end

    def open(_, _), do: {:error, :bad_spec}

    @impl true
    def send_frame(%{observer: observer} = state, frame) do
      send(observer, {:mock_send, frame})
      {:accepted, state}
    end

    @impl true
    def handle_info(state, {:mock_frame, bytes}), do: {:frame, bytes, state}
    def handle_info(state, :mock_lost), do: {:lost, state}
    def handle_info(_state, _msg), do: :unmatched

    @impl true
    def close(%{observer: observer}) do
      send(observer, :mock_close)
      :ok
    end

    @impl true
    def handle(state), do: state.observer

    def valid_spec?(pid), do: is_pid(pid)
  end

  defmodule Provider do
    def launch(profile, %{observer: observer}) do
      send(observer, {:launch, profile.channel})
      {:ok, :accepted}
    end
  end

  defp sample_profile(channel) do
    release = String.duplicate("a", 64)

    definition = %Definition{
      ref: OperationRef.new("op", "iface"),
      binding_id: "binding",
      adapter: __MODULE__,
      spec: %{},
      result: :copy
    }

    {:ok, catalog} = Catalog.new(release, "deployment", [definition])

    %{
      id: "carrier-test",
      exe: "/explicit/program",
      argv: [],
      env: %{},
      catalog: catalog,
      digest: String.duplicate("b", 64),
      release: release,
      channel: channel
    }
  end

  test "Carrier.resolve and Direct admission validate pluggable carriers and :local" do
    me = self()
    assert {:ok, LocalPort, _} = Carrier.resolve({:local, __ENV__.file})
    assert {:error, :invalid_carrier} = Carrier.resolve({:local, "relative"})
    assert {:error, :invalid_carrier} = Carrier.resolve({:carrier, MockCarrier, :bad_spec})
    refute LocalSocket.supported_abi?(~c"sparc-linux-gnu")
    assert {:ok, MockCarrier, ^me} = Carrier.resolve({:carrier, MockCarrier, me})
    assert {:error, :invalid_carrier} = Carrier.resolve({:carrier, NonExistentCarrierMod, :x})
    assert {:error, :invalid_carrier} = Carrier.resolve(:unknown_channel)

    assert Carrier.valid?(MockCarrier, self())
    refute Carrier.valid?(MockCarrier, :not_a_pid)
    refute Carrier.valid?(NonExistentCarrierMod, :any)

    assert {:ok, :accepted} =
             Snakepit.Direct.start_link(
               sample_profile({:carrier, MockCarrier, self()}),
               %{provider: Provider, observer: self()}
             )

    assert_receive {:launch, {:carrier, MockCarrier, pid}} when pid == self()

    assert {:error, %{code: :invalid_channel}} =
             Snakepit.Direct.start_link(
               sample_profile({:carrier, MockCarrier, :bad_spec}),
               %{provider: Provider, observer: self()}
             )

    if LocalSocket.available?() do
      assert {:ok, LocalSocket, :abstract} = Carrier.resolve(:local)

      assert {:ok, :accepted} =
               Snakepit.Direct.start_link(
                 sample_profile(:local),
                 %{provider: Provider, observer: self()}
               )

      assert_receive {:launch, :local}
    else
      assert {:error, :local_channel_unavailable} = Carrier.resolve(:local)

      assert {:error, %{code: :invalid_channel}} =
               Snakepit.Direct.start_link(
                 sample_profile(:local),
                 %{provider: Provider, observer: self()}
               )
    end
  end

  if :os.type() == {:unix, :linux} do
    test "LocalSocket authenticates via SO_PEERCRED + mutual 32-byte secrets and round-trips frames including 1 MiB" do
      assert LocalSocket.available?()
      os_pid = String.to_integer(System.pid())
      {:ok, cstate, bootstrap, ^os_pid} = LocalSocket.open(:abstract, os_pid)

      <<name_bytes::binary-size(16), client_secret::binary-size(32),
        server_secret::binary-size(32)>> =
        bootstrap

      assert {:accepted, cstate} =
               LocalSocket.send_frame(cstate, <<os_pid::32, bootstrap::binary>>)

      assert_receive msg, 5_000
      assert {:frame, "bound", cstate} = LocalSocket.handle_info(cstate, msg)

      addr = %{
        family: :local,
        path: <<0, "snakepit-", Base.encode16(name_bytes, case: :lower)::binary>>
      }

      parent = self()

      client =
        spawn_link(fn ->
          {:ok, sock} = :socket.open(:local, :stream, :default)
          :ok = :socket.connect(sock, addr)
          :ok = :socket.send(sock, client_secret)
          {:ok, ^server_secret} = recv_n(sock, 32)
          send(parent, :client_authed)

          # Echo 2 frames (small + 1 MiB)
          for _ <- 1..2 do
            {:ok, <<n::32>>} = recv_n(sock, 4)
            {:ok, body} = recv_n(sock, n)
            :ok = :socket.send(sock, <<n::32, body::binary>>)
          end

          receive do
            :stop -> :socket.close(sock)
          end
        end)

      assert_receive :client_authed, 5_000
      assert_receive conn_msg, 5_000
      assert {:frame, "connected", cstate} = LocalSocket.handle_info(cstate, conn_msg)

      # Small PG2-sized physical frame
      small_body = "hello-pg2-frame"
      small_frame = <<byte_size(small_body)::32, small_body::binary>>
      assert {:accepted, cstate} = LocalSocket.send_frame(cstate, small_frame)
      assert_receive reply1_msg, 5_000
      assert {:frame, ^small_frame, cstate} = LocalSocket.handle_info(cstate, reply1_msg)

      # 1 MiB physical frame
      big_body = :binary.copy(<<0, 1, 2, 3, 4, 5, 6, 7>>, 131_072)
      big_frame = <<byte_size(big_body)::32, big_body::binary>>
      assert {:accepted, cstate} = LocalSocket.send_frame(cstate, big_frame)
      assert_receive reply2_msg, 5_000
      assert {:frame, ^big_frame, cstate} = LocalSocket.handle_info(cstate, reply2_msg)

      send(client, :stop)
      assert :ok = LocalSocket.close(cstate)
    end

    test "setup cannot substitute a different process after open" do
      pid = String.to_integer(System.pid())
      {:ok, state, bootstrap, ^pid} = LocalSocket.open(:abstract, pid)
      {:accepted, _} = LocalSocket.send_frame(state, <<pid + 1::32, bootstrap::binary>>)
      assert_receive message, 5_000
      assert {:lost, _} = LocalSocket.handle_info(state, message)
    end

    test "LocalSocket rejects wrong SO_PEERCRED PID" do
      wrong_pid = String.to_integer(System.pid()) + 1
      {:ok, cstate, bootstrap, ^wrong_pid} = LocalSocket.open(:abstract, wrong_pid)

      <<name_bytes::binary-size(16), client_secret::binary-size(32), _::binary-size(32)>> =
        bootstrap

      assert {:accepted, cstate} =
               LocalSocket.send_frame(cstate, <<wrong_pid::32, bootstrap::binary>>)

      assert_receive bound_msg, 5_000
      assert {:frame, "bound", cstate} = LocalSocket.handle_info(cstate, bound_msg)

      addr = %{
        family: :local,
        path: <<0, "snakepit-", Base.encode16(name_bytes, case: :lower)::binary>>
      }

      {:ok, sock} = :socket.open(:local, :stream, :default)
      :ok = :socket.connect(sock, addr)
      _ = :socket.send(sock, client_secret)

      assert_receive down_msg, 5_000
      assert {:lost, _} = LocalSocket.handle_info(cstate, down_msg)
      :socket.close(sock)
    end

    test "LocalSocket rejects wrong client secret and unsolicited idle bytes" do
      os_pid = String.to_integer(System.pid())

      # 1. Wrong client secret
      {:ok, cstate1, bootstrap1, ^os_pid} = LocalSocket.open(:abstract, os_pid)
      <<name1::binary-size(16), _::binary-size(64)>> = bootstrap1
      {:accepted, cstate1} = LocalSocket.send_frame(cstate1, <<os_pid::32, bootstrap1::binary>>)
      assert_receive bound1, 5_000
      {:frame, "bound", cstate1} = LocalSocket.handle_info(cstate1, bound1)

      {:ok, sock1} = :socket.open(:local, :stream, :default)

      :ok =
        :socket.connect(sock1, %{
          family: :local,
          path: <<0, "snakepit-", Base.encode16(name1, case: :lower)::binary>>
        })

      :ok = :socket.send(sock1, :binary.copy(<<0>>, 32))
      assert_receive lost1, 5_000
      assert {:lost, _} = LocalSocket.handle_info(cstate1, lost1)
      :socket.close(sock1)

      # 2. Unsolicited byte while idle after handshake
      {:ok, cstate2, bootstrap2, ^os_pid} = LocalSocket.open(:abstract, os_pid)
      <<name2::binary-size(16), cs2::binary-size(32), ss2::binary-size(32)>> = bootstrap2
      {:accepted, cstate2} = LocalSocket.send_frame(cstate2, <<os_pid::32, bootstrap2::binary>>)
      assert_receive bound2, 5_000
      {:frame, "bound", cstate2} = LocalSocket.handle_info(cstate2, bound2)

      {:ok, sock2} = :socket.open(:local, :stream, :default)

      :ok =
        :socket.connect(sock2, %{
          family: :local,
          path: <<0, "snakepit-", Base.encode16(name2, case: :lower)::binary>>
        })

      :ok = :socket.send(sock2, cs2)
      {:ok, ^ss2} = recv_n(sock2, 32)
      assert_receive conn2, 5_000
      {:frame, "connected", cstate2} = LocalSocket.handle_info(cstate2, conn2)

      :ok = :socket.send(sock2, <<42>>)
      assert_receive lost2, 5_000
      assert {:lost, _} = LocalSocket.handle_info(cstate2, lost2)
      :socket.close(sock2)
    end

    test "LocalSocket translates carrier owner kill cleanly to {:lost, state}" do
      os_pid = String.to_integer(System.pid())
      {:ok, cstate, _bootstrap, ^os_pid} = LocalSocket.open(:abstract, os_pid)
      owner = LocalSocket.handle(cstate)
      assert is_pid(owner)
      Process.exit(owner, :kill)
      assert_receive down_msg, 5_000
      assert {:lost, _} = LocalSocket.handle_info(cstate, down_msg)
    end

    defp recv_n(sock, n), do: recv_n(sock, n, [])
    defp recv_n(_sock, 0, acc), do: {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

    defp recv_n(sock, rem, acc) do
      case :socket.recv(sock, rem, 5_000) do
        {:ok, chunk} when byte_size(chunk) == rem ->
          {:ok, IO.iodata_to_binary(Enum.reverse([chunk | acc]))}

        {:ok, chunk} when byte_size(chunk) > 0 ->
          recv_n(sock, rem - byte_size(chunk), [chunk | acc])

        other ->
          other
      end
    end
  end
end
