defmodule Foundation.TLSTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.Services, as: S
  alias Snakepit.Qualification.Packages.{Files, Command}
  alias Snakepit.Worker.Endpoint
  @moduletag timeout: 600_000
  @root Path.expand("../../../../..", __DIR__)
  setup_all do
    host = Foundation.Support.host()
    {:ok, services: S.prepare(host, Path.join(System.fetch_env!("SNAKEPIT_FOUNDATION_OUTPUT"), "transport-services"))}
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
        for _ <- 1..4, do: assert(match?({:error, _}, S.endpoint(service, opts)))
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
  @tag foundation_witness: "Q17.transport.local"
  test "the real target-native local relay authenticates its child and retains cancellation ownership", %{services: ctx} do
    Command.run!(ctx.host["tools"]["cargo"], ["test", "--manifest-path", "native/Cargo.toml", "--offline", "--locked",
      "--target", ctx.target, "-p", "snakepit-local", "--test", "carrier"], @root, ctx.env, ctx.logs)
    Command.run!(ctx.host["tools"]["cargo"], ["test", "--manifest-path", "native/Cargo.toml", "--offline", "--locked",
      "--target", ctx.target, "-p", "snakepit-guest", "--features", "tls"], @root, ctx.env, ctx.logs)
    assert File.regular?(Path.join(ctx.root, "build.json"))
  end
end
