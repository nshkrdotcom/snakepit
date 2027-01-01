defmodule Foundation.ExternalTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.Services, as: S
  alias Snakepit.Worker.Endpoint
  @moduletag timeout: 600_000
  setup_all do
    host = Foundation.Support.host()
    {:ok, services: S.prepare(host, Path.join(System.fetch_env!("SNAKEPIT_FOUNDATION_OUTPUT"), "external-services"))}
  end
  defp await_state(endpoint, token, expected, end_at) do
    receive do
      {:snakepit_eligibility, ^token, _} ->
        if Endpoint.status(endpoint).eligibility == expected,
          do: :ok, else: await_state(endpoint, token, expected, end_at)
    after max(0, end_at - S.now()) -> flunk("causal endpoint state #{expected} was not observed") end
  end
  defp repeat_refused(service, factories) do
    history = S.history(service)
    assert Enum.count(history, &(&1["kind"] == "factory_entered")) == factories
    refute Enum.any?(history, &(&1["kind"] == "second_factory_entered"))
    [active] = Enum.filter(history, &(&1["kind"] == "repeat_active"))
    assert active["value"]["reason"] in ["initialization_failed", "InitializationFailed"]
    assert active["value"]["cleanup"] == %{"state" => "unresolved", "reason_code" => "cleanup_unknown"}
    [repeat] = Enum.filter(history, &(&1["kind"] == "repeat"))
    assert repeat["value"]["reason"] in ["initialization_failed", "InitializationFailed"]
    assert Enum.count(history, &(&1["kind"] == "closed")) <= 1
  end
  defp positive(ctx, language) do
    service = S.start(ctx, language)
    try do
      assert {:ok, endpoint} = S.endpoint(service)
      {:ok, token, ^endpoint, _} = Endpoint.subscribe(endpoint, self())
      request = S.request("echo", "must not run")
      invalid = put_in(request.trace.span_id, request.trace.trace_id)
      assert %{status: :rejected, error: %{code: :invalid_correlation}} = Endpoint.invoke(endpoint, invalid)

      values = [nil, true, false, 17, Integer.pow(2, 128), "\u03bb", %Snakepit.Core.Value.Bytes{data: <<0, 255, 128>>}, [1, %{"nested" => "value"}]]
      for value <- values do
        request = S.request("echo", value)
        assert %{status: :completed, value: ^value, error: nil, attempt_id: attempt} = Endpoint.invoke(endpoint, request)
        assert attempt == request.attempt_id
      end
      assert %{status: :completed, error: %{code: "foreign_error"}} = Endpoint.invoke(endpoint, S.request("fail"))
      history = S.history(service)
      assert Enum.count(history, &(&1["kind"] == "constructed")) == 1
      assert Enum.count(history, &(&1["kind"] == "effect")) == length(values) + 1
      [construction] = Enum.filter(history, &(&1["kind"] == "constructed"))
      assert construction["value"]["custody_ref"] == nil
      assert Endpoint.status(endpoint).ownership == :attached
      assert :ok = Endpoint.drain(endpoint)
      assert :ok = await_state(endpoint, token, :drained, S.now() + 10_000)
      {termination, service} = S.done(service)
      assert termination["cleanup"] == %{"state" => "complete"}
      assert S.owner_alive?(service)
      repeat_refused(service, 1)
      assert :ok = S.finish(service)
      GenServer.stop(endpoint)
    after S.cleanup(service) end
  end
  test "installed Python SDK serves copied semantics over actual mTLS without Sub", %{services: ctx}, do: positive(ctx, :python)
  test "extracted Rust SDK serves copied semantics over actual mTLS without Sub", %{services: ctx}, do: positive(ctx, :rust)

  test "late terminal delivery refines only retained metadata and Endpoint has no external kill right", %{services: ctx} do
    for language <- [:python, :rust] do
      service = S.start(ctx, language)
      try do
        parent = self()
        sink = fn event, _, metadata -> send(parent, {:foundation_observation, event, metadata}) end
        assert {:ok, endpoint} = S.endpoint(service, telemetry_sink: sink)
        request = S.request("hold", "immutable caller result", 500)
        task = Task.async(fn -> Endpoint.invoke(endpoint, request) end)
        service = S.effect(service, S.now() + 5000)
        :ok = :sys.suspend(endpoint)
        try do
          assert true == S.release_effect(service)
          {"PCOM", service} = S.read(service, 4, S.now() + 400)
          # The actual SDK committed within its unchanged attempt budget. Its
          # authenticated terminal queues while the authority is causally held.
          unknown = Task.await(task, 5000)
          assert unknown.status == :unknown
          assert S.owner_alive?(service)
          :ok = :sys.resume(endpoint)
          assert_receive {:foundation_observation, [:snakepit, :attempt, :evidence], metadata}, 5000
        assert metadata.knowledge_revision == 1
        after_late = :sys.get_state(endpoint).recent_attempt
        assert after_late.delivery_status == :unknown
        assert after_late.knowledge_revision == 1
        refute Map.has_key?(after_late, :outcome)
        assert byte_size(after_late.terminal_digest) == 32
        assert unknown.status == :unknown
        assert Endpoint.status(endpoint).eligibility == :quarantined
        assert Endpoint.status(endpoint).unresolved_cleanup_count > 0
        assert Enum.count(S.history(service), &(&1["kind"] == "effect")) == 1
        {_, service} = S.done(service, S.now() + 12_000)
        assert S.owner_alive?(service)
        repeat_refused(service, 1)
        assert :ok = S.finish(service)
          GenServer.stop(endpoint)
        after
          if Process.alive?(endpoint), do: :sys.resume(endpoint)
        end
      after S.cleanup(service) end
    end
    # A distinct actual process holds foreign execution beyond the caller end.
    # There can be no late-completed claim from a driver that never sent a valid
    # terminal; the external owner, and only that owner, releases the barrier.
    for language <- [:python, :rust] do
      service = S.start(ctx, language)
      try do
        {:ok, endpoint} = S.endpoint(service)
        task = Task.async(fn -> Endpoint.invoke(endpoint, S.request("hold", "uncertain", 300)) end)
        service = S.effect(service, S.now() + 2000)
        assert %{status: :unknown} = Task.await(task, 5000)
        assert S.owner_alive?(service)
        assert Endpoint.status(endpoint).unresolved_cleanup_count > 0
        true = S.release_effect(service)
        {_, service} = S.done(service, S.now() + 12_000)
        assert Enum.count(S.history(service), &(&1["kind"] == "effect")) == 1
        assert :ok = S.finish(service)
        GenServer.stop(endpoint)
      after S.cleanup(service) end
    end
  end

  test "fresh processes refuse second serving after failed cleanup, expiry, transport loss and partial factory failure", %{services: ctx} do
    for language <- [:python, :rust], cause <- [:unresolved, :expiry, :transport, :factory] do
      options = case cause do
        :unresolved -> [cleanup: "unresolved"]
        :factory -> [factory_failure: true]
        _ -> []
      end
      service = S.start(ctx, language, options)
      try do
        if cause == :factory do
          assert :ok = S.refused_endpoint!(service, [], :retained)
          {termination, service} = S.done(service)
          assert termination["cleanup"] == %{"state" => "unresolved", "reason_code" => "cleanup_unknown"}
          repeat_refused(service, 1)
          assert :ok = S.finish(service)
        else
          assert {:ok, endpoint} = S.endpoint(service, grant_ms: if(cause == :expiry, do: 1000, else: ctx.inputs["grant_ms"]))
          {:ok, token, ^endpoint, _} = Endpoint.subscribe(endpoint, self())
          case cause do
            :unresolved ->
              assert %{status: :completed, value: "known"} = Endpoint.invoke(endpoint, S.request("echo", "known"))
              assert :ok = Endpoint.drain(endpoint)
              assert :ok = await_state(endpoint, token, :quarantined, S.now() + 10_000)
              assert Endpoint.status(endpoint).unresolved_cleanup_count > 0
            :transport ->
              session = :sys.get_state(endpoint).connection
              assert is_pid(session)
              Process.exit(session, :kill)
            :expiry -> :ok
          end
          {termination, service} = S.done(service)
          if cause == :unresolved, do: assert(termination["cleanup"] == %{"state" => "unresolved", "reason_code" => "finalizer_failed"})
          assert S.owner_alive?(service)
          repeat_refused(service, 1)
          assert :ok = S.finish(service)
          GenServer.stop(endpoint)
        end
      after S.cleanup(service) end
    end
  end
end
