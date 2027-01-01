defmodule Snakepit.CarrierTest do
  use ExUnit.Case, async: true

  alias Snakepit.Carrier
  alias Snakepit.Carrier.{LocalPort, LocalSocket, TLS}
  alias Snakepit.Core.{Catalog, Definition, OperationRef}

  test "the private stdio record omits both routes with JSON null" do
    bytes = Snakepit.Bootstrap.encode(String.duplicate("a", 32), <<0::256>>)
    assert %{"carrier" => nil, "local_bootstrap" => nil} = JSON.decode!(bytes)
  end

  defmodule MockCarrier do
    @behaviour Snakepit.Carrier

    @impl true
    def open(observer, context) when is_pid(observer) and is_map(context) do
      bootstrap = :crypto.strong_rand_bytes(80)
      send(observer, {:mock_open, context.deadline, bootstrap})

      {:ok, %{observer: observer, closed: false, bound: false},
       {:inherited_bootstrap, %{local_bootstrap: bootstrap}}}
    end

    def open(_, _), do: {:error, :bad_spec}

    @impl true
    def bind(%{bound: false} = state, %{os_pid: pid, custody_ref: reference})
        when is_integer(pid) and pid > 0 and not is_nil(reference),
        do: {:ok, %{state | bound: true}, %{os_pid: pid, custody_ref: reference}}

    def bind(_, _), do: {:error, :invalid_acquired_peer}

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
      ref:
        OperationRef.new("op", "299282db6414542452e768ab8c21d5bf6317fd023f94702c54a5b59b527fb3d5"),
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
    |> Snakepit.Test.GuestFixture.profile()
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

  @tag :tmp_dir
  test "TLS 1.3 reserves a real listener before acquisition", %{tmp_dir: dir} do
    on_exit(fn -> File.rm_rf!(dir) end)
    opts = :public_key.pkix_test_data(%{root: [], intermediates: [], peer: []})
    {type, key} = opts[:key]
    cert = Path.join(dir, "cert.pem")
    private = Path.join(dir, "key.pem")
    File.write!(cert, :public_key.pem_encode([{:Certificate, opts[:cert], :not_encrypted}]))
    File.write!(private, :public_key.pem_encode([{type, key, :not_encrypted}]))

    spec = %{
      role: :accept,
      bind_address: "127.0.0.1",
      advertised_host: "127.0.0.1",
      endpoint_host: nil,
      port: 0,
      peer_name: "guest.test",
      credential_ref: "server",
      trust_ref: "ca",
      connect_timeout_ms: 5000,
      handshake_timeout_ms: 5000
    }

    config = %{
      credentials: %{"server" => %{certfile: cert, keyfile: private}},
      trust: %{"ca" => %{cacertfile: cert}}
    }

    context = %{deadline: System.monotonic_time(:millisecond) + 5000, transport_config: config}

    assert {:ok, state, {:inherited_bootstrap, %{carrier: %{"port" => port, "role" => "dial"}}}} =
             TLS.open(spec, context)

    assert port in 1..65535
    assert :ok = Carrier.retire(TLS, state)
  end

  test "TLS refuses application frames before its one acquired-peer bind" do
    ref = make_ref()

    state = %{
      owner: self(),
      ref: ref,
      bound: false,
      gate: :atomics.new(1, signed: false),
      deadline: System.monotonic_time(:millisecond) + 1000
    }

    frame = <<5::32, "PG3", 0, 0>>
    assert {:lost, ^state} = TLS.send_frame(state, frame)
    refute_received {:send, ^ref, _, _, _}

    assert {:ok, bound, %{custody_ref: nil, route: :mutual_tls}} =
             TLS.bind(state, %{custody_ref: nil, attached: true})

    assert_receive {:bind, ^ref, %{custody_ref: nil, attached: true}}
    assert bound.bound
    assert {:error, :carrier_already_bound} = TLS.bind(bound, %{custody_ref: nil, attached: true})
  end

  test "TLS cannot opt out of certificate identity or increase finite transport bounds" do
    spec = %{
      role: :dial,
      bind_address: nil,
      advertised_host: nil,
      endpoint_host: "127.0.0.1",
      port: 443,
      peer_name: "approved.invalid",
      credential_ref: "client",
      trust_ref: "ca",
      connect_timeout_ms: 1000,
      handshake_timeout_ms: 1000
    }

    assert TLS.valid_spec?(spec)

    for extra <- [
          %{verify: :verify_none},
          %{verify_peer: false},
          %{insecure: true},
          %{versions: [:"tlsv1.2"]},
          %{packet_size: 16_777_216},
          %{depth: :infinity}
        ] do
      refute TLS.valid_spec?(Map.merge(spec, extra))
    end

    for field <- [:connect_timeout_ms, :handshake_timeout_ms], value <- [0, 10_001, :infinity] do
      refute TLS.valid_spec?(Map.put(spec, field, value))
    end
  end

  test "external Guest admission normalizes omitted transport configuration before acquisition" do
    spec = %{
      role: :dial,
      bind_address: nil,
      advertised_host: nil,
      endpoint_host: "127.0.0.1",
      port: 443,
      peer_name: "approved.invalid",
      credential_ref: "client",
      trust_ref: "ca",
      connect_timeout_ms: 1000,
      handshake_timeout_ms: 1000
    }

    channel = {:carrier, TLS, spec}

    options = %{
      profile: sample_profile(channel),
      channel: channel,
      authority_id: "carrier-authority",
      authority_epoch: String.duplicate("1", 32)
    }

    assert {:ok, normalized} = Snakepit.Binding.Guest.validate_options(options)
    assert normalized.transport_config == %{}
    assert Map.delete(normalized, :transport_config) == options
    assert {:ok, ^normalized} = Snakepit.Binding.Guest.validate_options(normalized)

    assert {:error, %{code: :invalid_guest_binding}} =
             Snakepit.Binding.Guest.validate_options(Map.put(options, :transport_config, nil))
  end

  if :os.type() == {:unix, :linux} do
    test "LocalSocket authenticates via SO_PEERCRED + mutual 32-byte secrets and round-trips frames including 1 MiB" do
      assert LocalSocket.available?()
      os_pid = String.to_integer(System.pid())
      {cstate, bootstrap} = open_bound(os_pid)

      <<name_bytes::binary-size(16), client_secret::binary-size(32),
        server_secret::binary-size(32)>> =
        bootstrap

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

      # The carrier treats physical PG3 frame bytes as opaque.
      small_body = "hello-pg3-frame"
      small_frame = <<byte_size(small_body)::32, small_body::binary>>
      assert {:accepted, cstate} = LocalSocket.send_frame(cstate, small_frame)
      assert_receive reply1_msg, 5_000
      assert {:frame, ^small_frame, cstate} = LocalSocket.handle_info(cstate, reply1_msg)

      # 1 MiB physical frame
      big_body = :binary.copy(<<0, 1, 2, 3, 4, 5, 6, 7>>, 131_072)
      big_frame = <<byte_size(big_body)::32, big_body::binary>>
      cstate = Carrier.deadline(cstate, cstate.deadline, 8_388_608)
      assert {:accepted, cstate} = LocalSocket.send_frame(cstate, big_frame)
      assert_receive reply2_msg, 5_000
      assert {:frame, ^big_frame, cstate} = LocalSocket.handle_info(cstate, reply2_msg)

      send(client, :stop)
      assert :ok = LocalSocket.close(cstate)
    end

    test "setup cannot substitute a different process after open" do
      pid = String.to_integer(System.pid())
      {:ok, unbound, {:inherited_bootstrap, _}} = LocalSocket.open(:abstract, context())
      on_exit(fn -> LocalSocket.close(unbound) end)
      assert {:lost, ^unbound} = LocalSocket.send_frame(unbound, <<5::32, "PG3", 0, 0>>)

      assert {:error, :invalid_acquired_peer} =
               LocalSocket.bind(unbound, %{os_pid: pid, custody_ref: nil})

      assert {:ok, state, _} = LocalSocket.bind(unbound, peer(pid))
      assert {:error, :invalid_acquired_peer} = LocalSocket.bind(state, peer(pid + 1))
    end

    test "LocalSocket rejects wrong SO_PEERCRED PID" do
      wrong_pid = String.to_integer(System.pid()) + 1
      {cstate, bootstrap} = open_bound(wrong_pid)

      <<name_bytes::binary-size(16), client_secret::binary-size(32), _::binary-size(32)>> =
        bootstrap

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
      {cstate1, bootstrap1} = open_bound(os_pid)
      <<name1::binary-size(16), _::binary-size(64)>> = bootstrap1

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
      {cstate2, bootstrap2} = open_bound(os_pid)
      <<name2::binary-size(16), cs2::binary-size(32), ss2::binary-size(32)>> = bootstrap2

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
      {cstate, _bootstrap} = open_bound(os_pid)
      owner = LocalSocket.handle(cstate)
      assert is_pid(owner)
      Process.exit(owner, :kill)
      assert_receive down_msg, 5_000
      assert {:lost, _} = LocalSocket.handle_info(cstate, down_msg)
    end

    defp context, do: %{deadline: System.monotonic_time(:millisecond) + 10_000}

    defp peer(pid),
      do: %{
        os_pid: pid,
        custody_ref: %{
          "provider" => "fixture.owner",
          "identity_sha256" => String.duplicate("a", 64)
        }
      }

    defp open_bound(pid) do
      assert {:ok, reserved, {:inherited_bootstrap, %{local_bootstrap: bootstrap}}} =
               LocalSocket.open(:abstract, context())

      on_exit(fn -> LocalSocket.close(reserved) end)

      assert {:ok, state, %{os_pid: ^pid, peer: :local_kernel}} =
               LocalSocket.bind(reserved, peer(pid))

      {state, bootstrap}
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
