defmodule Foundation.TLSTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.Services, as: S
  alias Snakepit.Qualification.Packages.{Files, Command}
  alias Snakepit.Worker.Endpoint
  @moduletag timeout: 600_000
  @root Path.expand("../../../../..", __DIR__)
  setup_all do
    host = Foundation.Support.host()
    services = S.prepare(host, Path.join(System.fetch_env!("SNAKEPIT_FOUNDATION_OUTPUT"), "transport-services"))
      |> S.prepare_native_transports!()
    on_exit(fn -> S.cleanup_native_transports!(services) end)
    {:ok, services: services}
  end
  defp closed(endpoint, service) do
    {:ok, token, ^endpoint, _} = Endpoint.subscribe(endpoint, self())
    :ok = Endpoint.drain(endpoint)
    await_closed(endpoint, token, S.now() + 10_000)
    {termination, service} = S.done(service)
    assert termination["cleanup"] == %{"state" => "complete"}
    :ok = S.finish(service)
    GenServer.stop(endpoint)
  end
  defp await_closed(endpoint, token, end_at) do
    receive do
      {:snakepit_eligibility, ^token, _} ->
        if Endpoint.status(endpoint).eligibility == :drained,
          do: :ok, else: await_closed(endpoint, token, end_at)
    after max(0, end_at - S.now()) -> flunk("actual close receipt was not observed") end
  end

  @tag foundation_witness: "Q17.transport.mtls"
  test "actual IPv4 and IPv6 routes authenticate a separate DNS certificate identity", %{services: ctx} do
    for language <- [:python, :rust], address <- ["127.0.0.1", "::1"] do
      service = S.start(%{ctx | inputs: %{ctx.inputs | "address" => address}}, language)
      try do
        assert service.selected_port > 0
        assert {:ok, endpoint} = S.endpoint(service)
        assert %{status: :completed, value: "authenticated"} = Endpoint.invoke(endpoint, S.request("echo", "authenticated"))
        assert Enum.count(S.history(service), &(&1["kind"] == "effect")) == 1
        closed(endpoint, service)
      after S.cleanup(service) end
    end
  end
  @tag foundation_witness: "Q17.transport.identity"
  test "valid CA with wrong authorized identity and malformed routes have positive zero-effect evidence", %{services: ctx} do
    for language <- [:python, :rust], attack <- [:controller, :service] do
      service = S.start(ctx, language)
      try do
        opts = if attack == :controller, do: [credential: "other"], else: [peer_name: "other.service.invalid"]
        # The finite SDK candidate budget is consumed by four actual failed
        # conversations. None may construct the foreign handler.
        for _ <- 1..4, do: assert(:ok == S.refused_endpoint!(service, opts))
        {termination, service} = S.done(service, S.now() + 12_000)
        assert termination["cleanup"] == %{"state" => "complete"}
        refute Enum.any?(S.history(service), &(&1["kind"] in ~w(factory_entered constructed effect)))
        assert :ok = S.finish(service)
      after S.cleanup(service) end
    end
    for text <- ["localhost", "127.00.0.1", "+127.0.0.1", "127.0.0.1:7", "[::1]", "fe80::1%lo", "::ffff:127.0.0.1", "0.0.0.0", "::", "224.0.0.1"] do
      assert {:error, _} = Snakepit.Carrier.TLS.numeric(text)
    end
    assert {:ok, _, "0000:0000:0000:0000:0000:0000:0000:0001"} = Snakepit.Carrier.TLS.numeric("::1")
  end
  @tag foundation_witness: "Q17.transport.deadline"
  test "missing or saturated one-shot observation cannot report ready or construct a workload", %{services: ctx} do
    for observer <- ["missing", "blocked"] do
      service = S.start(ctx, :rust, observer: observer)
      try do
        {termination, service} = S.done(service, S.now() + ctx.inputs["readiness_ms"] + 2000)
        assert termination["cleanup"] == %{"state" => "complete"}
        refute Enum.any?(S.history(service), &(&1["kind"] in ~w(factory_entered effect)))
        assert :ok = S.finish(service)
      after S.cleanup(service) end
    end
    # The native Python suite contains actual partial-prefix/body, nonreading
    # writer, TLS WANT/buffer and platform pipe-worker ownership assertions.
    output = Path.join(ctx.root, "transport-python.json")
    Command.run!(ctx.host["tools"]["python"], ["-B", "tools/qualify_python_sdk.py", "--output", output, "--target", ctx.target, "--openssl", ctx.host["tools"]["openssl"]], @root, ctx.env, ctx.logs)
    report = Files.read_json(output)
    assert report["state"] == "executed_passed" and report["skipped"] == 0
    assert Enum.any?(report["case_ids"], &String.contains?(&1, "test_transport_deadlines"))
  end
  @tag foundation_witness: "Q17.rust.mtls_buffered"
  test "native Rust TLS mutual_authentication_and_buffered_plaintext", %{services: ctx} do
    assert %{"state" => "executed_passed"} = S.native_tls!(ctx, "mutual_authentication_and_buffered_plaintext")
  end
  @tag foundation_witness: "Q17.rust.identity_alpn_chain"
  test "native Rust TLS identity_alpn_and_untrusted_chain_refuse", %{services: ctx} do
    assert %{"state" => "executed_passed"} = S.native_tls!(ctx, "identity_alpn_and_untrusted_chain_refuse")
  end
  @tag foundation_witness: "Q17.rust.candidate_capacity"
  test "native Rust TLS candidate_limit_and_original_readiness", %{services: ctx} do
    assert %{"state" => "executed_passed"} = S.native_tls!(ctx, "candidate_limit_and_original_readiness")
  end
  @tag foundation_witness: "Q17.rust.partial_write_deadline"
  test "native Rust TLS partial_frame_and_nonreading_write_preserve_end", %{services: ctx} do
    assert %{"state" => "executed_passed"} = S.native_tls!(ctx, "partial_frame_and_nonreading_write_preserve_end")
  end
  @tag foundation_witness: "Q17.rust.preexpired"
  test "native Rust TLS preexpired_operations_do_not_write_a_prefix", %{services: ctx} do
    assert %{"state" => "executed_passed"} = S.native_tls!(ctx, "preexpired_operations_do_not_write_a_prefix")
  end
  @tag foundation_witness: "Q17.rust.stale_sibling"
  test "native Rust TLS stale_socket_and_close_do_not_wait_for_peer", %{services: ctx} do
    assert %{"state" => "executed_passed"} = S.native_tls!(ctx, "stale_socket_and_close_do_not_wait_for_peer")
  end
  @tag foundation_witness: "Q17.rust.role_before_acquisition"
  test "native Rust TLS wrong_role_is_refused_before_acquisition", %{services: ctx} do
    assert %{"state" => "executed_passed"} = S.native_tls!(ctx, "wrong_role_is_refused_before_acquisition")
  end
  @tag foundation_witness: "Q17.transport.local"
  test "the real target-native local relay authenticates its child and retains cancellation ownership", %{services: ctx} do
    assert %{"state" => "executed_passed"} = S.native_local!(ctx, "actual_local_carrier_histories")
  end
  @tag foundation_witness: "Q17.local.cancellation_cuts"
  test "native local cancellation joins original helpers at preparation proof write reply and completion cuts", %{services: ctx} do
    assert %{"state" => "executed_passed"} = S.native_local!(ctx, "native_local_cancellation_cuts")
  end
  @tag foundation_witness: "Q17.local.independent_sibling"
  test "a held native local request cannot prevent an independently authenticated sibling", %{services: ctx} do
    assert %{"state" => "executed_passed"} = S.native_local!(ctx, "native_local_independent_sibling")
  end
  @tag foundation_witness: "Q17.local.frame_bounds"
  test "native local peer length is refused before its withheld body at Hello and selected limits", %{services: ctx} do
    assert %{"state" => "executed_passed"} = S.native_local!(ctx, "native_local_frame_bounds")
  end
  defp otp_carrier(ctx, deadline \\ nil) do
    pki = S.credentials(ctx, Path.join(ctx.root, "otp-pki-" <> S.id()))
    deadline = deadline || S.now() + 10_000
    spec = %{role: :accept, bind_address: "127.0.0.1", advertised_host: "127.0.0.1",
      endpoint_host: nil, port: 0, peer_name: "foundation.controller.invalid",
      credential_ref: "service", trust_ref: "ca", connect_timeout_ms: 1000, handshake_timeout_ms: 1000}
    profiles = %{credentials: %{"service" => %{certfile: Path.join(pki, "service.pem"), keyfile: Path.join(pki, "service.key")}},
      trust: %{"ca" => %{cacertfile: Path.join(pki, "ca.pem")}}}
    context = %{owner: make_ref(), deadline: deadline, limits: Snakepit.Core.GuestMessage.limits(),
      client_id: S.id(), launch_secret: nil, transport_config: profiles}
    {:ok, carrier, {:inherited_bootstrap, %{carrier: bootstrap}}} = Snakepit.Carrier.TLS.open(spec, context)
    on_exit(fn ->
      monitor = Process.monitor(carrier.owner)
      Snakepit.Carrier.TLS.close(carrier)
      receive do {:DOWN, ^monitor, :process, _, _} -> :ok
        after 12_000 -> raise "original OTP TLS carrier did not retire" end
      File.rm_rf!(pki)
    end)
    {carrier, bootstrap["port"], pki, deadline}
  end

  defp left!(deadline) do
    remaining = deadline - S.now()
    if remaining > 0, do: remaining, else: flunk("original TLS phase end elapsed")
  end

  defp client_options(pki, changes \\ []) do
    [certfile: String.to_charlist(Path.join(pki, "controller.pem")),
      keyfile: String.to_charlist(Path.join(pki, "controller.key")),
      cacertfile: String.to_charlist(Path.join(pki, "ca.pem")),
      verify: :verify_peer, server_name_indication: ~c"foundation.service.invalid",
      versions: [:"tlsv1.3"], alpn_advertised_protocols: ["snakepit-guest/4"],
      active: false, mode: :binary, packet: 4, packet_size: 8_388_608] |> Keyword.merge(changes)
  end

  @tag foundation_witness: "Q17.otp.prebind"
  test "actual OTP accept resources precede bind and application bytes wait for the original peer", %{services: ctx} do
    alias Snakepit.Carrier.TLS
    {carrier, port, pki, end_at} = otp_carrier(ctx)
    observer = self()
    {client, client_monitor} = spawn_monitor(fn ->
      {:ok, tcp} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], left!(end_at))
      send(observer, {:original_tcp_ready, self()})
      receive do :handshake -> :ok end
      {:ok, peer} = :ssl.connect(tcp, client_options(pki), left!(end_at))
      send(observer, {:original_tls_ready, self()})
      {:ok, payload} = :ssl.recv(peer, 0, left!(end_at))
      send(observer, {:original_peer_payload, self(), payload})
      :ok = :ssl.send(peer, payload)
      assert {:error, :closed} = :ssl.recv(peer, 0, left!(end_at))
      :ssl.close(peer, 0)
    end)
    on_exit(fn -> send(client, :handshake) end)
    assert_receive {:original_tcp_ready, ^client}, 1000
    frame = Snakepit.Core.Frame.encode(%{"type" => "string", "value" => "before/after bind"})
    assert {:lost, ^carrier} = TLS.send_frame(carrier, frame)
    ref = carrier.ref
    refute_received {:carrier_tls, ^ref, "connected"}
    assert {:ok, bound, %{route: :mutual_tls}} = TLS.bind(carrier, %{custody_ref: nil, attached: true})
    send(client, :handshake)
    assert_receive {:original_tls_ready, ^client}, 5000
    assert_receive {:carrier_tls, ^ref, "connected"}, 5000
    assert {:accepted, ^bound} = TLS.send_frame(bound, frame)
    <<_::32, payload::binary>> = frame
    assert_receive {:original_peer_payload, ^client, ^payload}, 5000
    assert_receive {:carrier_tls, ^ref, ^frame}, 5000
    assert :ok = Snakepit.Carrier.retire(TLS, bound)
    assert_receive {:DOWN, ^client_monitor, :process, ^client, :normal}, 5000
    assert {:error, :carrier_already_bound} = TLS.bind(bound, %{custody_ref: nil, attached: true})
  end

  @tag foundation_witness: "Q17.otp.alpn_version_certificate"
  test "actual OTP accept refuses old ALPN, TLS version, missing certificate and wrong controller identity", %{services: ctx} do
    alias Snakepit.Carrier.TLS
    {carrier, port, pki, end_at} = otp_carrier(ctx)
    assert {:ok, bound, _} = TLS.bind(carrier, %{custody_ref: nil, attached: true})
    attacks = [client_options(pki, alpn_advertised_protocols: ["snakepit-guest/3"]),
      client_options(pki, versions: [:"tlsv1.2"]),
      client_options(pki) |> Keyword.drop([:certfile, :keyfile]),
      client_options(pki, certfile: String.to_charlist(Path.join(pki, "other.pem")),
        keyfile: String.to_charlist(Path.join(pki, "other.key")))]
    for options <- attacks do
      case :ssl.connect({127, 0, 0, 1}, port, options, left!(end_at)) do
        {:ok, peer} ->
          # TLS1.3 may deliver the peer alert after connect; the carrier cannot
          # advertise a selected application conversation on this candidate.
          assert {:error, _} = :ssl.recv(peer, 0, left!(end_at))
          :ssl.close(peer, 0)
        {:error, _} -> :ok
      end
    end
    monitor = carrier.monitor
    owner = carrier.owner
    assert_receive {:DOWN, ^monitor, :process, ^owner, _}, 5000
    ref = carrier.ref
    refute_received {:carrier_tls, ^ref, "connected"}
    assert {:lost, ^bound} = TLS.send_frame(bound, Snakepit.Core.Frame.encode(%{"type" => "boolean", "value" => true}))
    assert :ok = Snakepit.Carrier.retire(TLS, bound)
  end

  @tag foundation_witness: "Q17.otp.handshake_deadline"
  test "a real stalled TLS candidate closes at the original handshake end before peer release", %{services: ctx} do
    alias Snakepit.Carrier.TLS
    {carrier, port, _, end_at} = otp_carrier(ctx)
    {:ok, raw} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 1000)
    try do
      {:ok, bound, _} = TLS.bind(carrier, %{custody_ref: nil, attached: true})
      # The raw socket remains open throughout the actual handshake timeout.
      assert {:error, :closed} = :gen_tcp.recv(raw, 0, 3000)
      assert S.now() < end_at
      ref = carrier.ref
      refute_received {:carrier_tls, ^ref, "connected"}
      assert Process.alive?(carrier.owner)
      # Reserved capacity remains owned by the original accept process after
      # this candidate, and close observes that same worker's actual DOWN.
      assert :ok = Snakepit.Carrier.retire(TLS, bound)
    after :gen_tcp.close(raw) end
  end

  @tag foundation_witness: "Q17.otp.frame_admission"
  test "OTP rejects an oversized outer length before the original peer releases any body", %{services: ctx} do
    alias Snakepit.Carrier.TLS
    for limit <- [32_768, 256, 65_536] do
      {carrier, port, pki, end_at} = otp_carrier(ctx)
      {:ok, bound, _} = TLS.bind(carrier, %{custody_ref: nil, attached: true})
      bound = if limit == 32_768, do: bound,
        else: Snakepit.Carrier.deadline(bound, end_at, limit)
      observer = self()
      {client, client_monitor} = spawn_monitor(fn ->
        {:ok, peer} = :ssl.connect({127, 0, 0, 1}, port, client_options(pki, packet: 0), left!(end_at))
        try do
          {:ok, <<size::32>>} = :ssl.recv(peer, 4, left!(end_at))
          {:ok, request} = :ssl.recv(peer, size, left!(end_at))
          send(observer, {:request_before_prefix, self(), byte_size(request)})
          :ok = :ssl.send(peer, <<limit + 1::32>>)
          send(observer, {:oversized_prefix_entered, self()})
          # No body bytes are ever supplied. Original native closure must
          # precede the original phase end while this peer remains alive.
          assert {:error, :closed} = :ssl.recv(peer, 1, left!(end_at))
        after :ssl.close(peer, 0) end
      end)
      on_exit(fn ->
        monitor = Process.monitor(client)
        receive do {:DOWN, ^monitor, :process, ^client, _} -> :ok
          after max(0, end_at - S.now()) + 1000 -> raise "original TLS prefix client still owns its socket" end
      end)
      ref = carrier.ref
      assert_receive {:carrier_tls, ^ref, "connected"}, 5000
      payload = if limit == 65_536, do: :binary.copy(<<0>>, 40_000), else: <<1>>
      frame = Snakepit.Core.Frame.encode(%{"type" => "bytes", "value" => payload})
      assert {:accepted, ^bound} = TLS.send_frame(bound, frame)
      assert_receive {:request_before_prefix, ^client, _}, 5000
      assert_receive {:oversized_prefix_entered, ^client}, 1000
      monitor = carrier.monitor
      owner = carrier.owner
      assert_receive {:DOWN, ^monitor, :process, ^owner, _}, 1500
      assert S.now() < end_at
      assert_receive {:DOWN, ^client_monitor, :process, ^client, :normal}, 1000
      refute_received {:carrier_tls, ^ref, _}
      assert :ok = Snakepit.Carrier.retire(TLS, bound)
    end
  end

end
