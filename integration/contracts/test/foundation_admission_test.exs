defmodule Foundation.AdmissionTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Admission, Executor, Outcome, Requirements}
  alias Foundation.Support, as: F
  alias Snakepit.Worker.Endpoint

  defmodule InvokeOnly do
    @behaviour Snakepit.Core.Executor
    def invoke(_, request, options) do
      {selection, evidence} = Foundation.Support.admission(request)

      case Snakepit.Core.Admission.final(request, selection, evidence, :ok, 0) do
        :ok ->
          Agent.update(options[:journal], &[request.attempt_id | &1])
          Snakepit.Core.Outcome.completed(request, request.operation.payload)

        {:error, reason} ->
          Snakepit.Core.Outcome.rejected(request, reason)
      end
    end
  end

  test "invoke-only Core backend requires no guest or custody package" do
    journal = start_supervised!({Agent, fn -> [] end})
    request = F.request("echo", [nil, 42])
    assert :ok = Executor.check(InvokeOnly.module_info(:exports), :invoke)
    assert {:error, _} = Executor.check(InvokeOnly.module_info(:exports), :resources)

    assert %Outcome{status: :completed, value: [nil, 42]} =
             InvokeOnly.invoke(nil, request, journal: journal)

    assert Agent.get(journal, & &1) == [request.attempt_id]
    denied = %{request | requirements: %Requirements{approved_fences: []}}
    assert %Outcome{status: :rejected} = InvokeOnly.invoke(nil, denied, journal: journal)
    assert Agent.get(journal, & &1) == [request.attempt_id]
  end

  test "attached final authority rejects unmet constraints before a foreign marker" do
    {endpoint, book} = F.endpoint()
    request = F.request("echo", "copied")

    assert %Outcome{status: :completed, value: "copied"} =
             Snakepit.Worker.Endpoint.invoke(endpoint, request)

    assert_receive {:foundation_effect, _, _}

    for invalid <- [
          %{request | requirements: %Requirements{approved_fences: []}},
          %{request | requirements: %Requirements{capabilities: %{"uninstalled" => true}}},
          %{request | operation: %{request.operation | namespace: "unapproved"}}
        ] do
      assert %Outcome{status: :rejected} = Snakepit.Worker.Endpoint.invoke(endpoint, invalid)
      assert length(F.history(book)) == 1
      refute_received {:foundation_effect, _, _}
    end
  end

  test "common final law checks owner, inlet, scope, lifetime and exact approved fence" do
    request = F.request()
    {selection, evidence} = F.admission(request)

    request = %{
      request
      | requirements: %Requirements{approved_fences: [selection.authority], isolation: :external}
    }

    assert :ok = Admission.final(request, selection, evidence, :ok, 999)
    assert {:error, _} = Admission.final(request, selection, evidence, :ok, 1000)

    for key <- [:caller_alive, :lane_reserved, :resources_authorized, :session_live] do
      assert {:error, _} =
               Admission.final(request, Map.put(selection, key, false), evidence, :ok, 0)
    end

    assert {:error, _} =
             Admission.final(request, selection, %{evidence | isolation: :embedded}, :ok, 0)

    assert {:error, _} = Admission.final(request, selection, evidence, {:error, :denied}, 0)
  end

  test "distinct installed provider retains original evidence and exact independent canonical commitment" do
    record = %{
      "provider" => "fixture.owner",
      "owner_id" => "owner-A",
      "generation" => String.duplicate("7", 32),
      "obligation_id" => String.duplicate("a", 32)
    }

    string = fn value -> <<6, byte_size(value)::32, value::binary>> end

    fields =
      Enum.sort(record)
      |> Enum.map(fn {key, value} ->
        encoded = if is_integer(value), do: <<3, value::signed-big-64>>, else: string.(value)
        [<<byte_size(key)::32, key::binary>>, encoded]
      end)

    canonical = IO.iodata_to_binary([<<"PG3", 0, 8, 4::32>>, fields])

    digest =
      :crypto.hash(:sha256, ["snakepit-custody/1", <<0, byte_size(canonical)::32>>, canonical])
      |> Base.encode16(case: :lower)

    sealed = Snakepit.Custody.seal_identity(%{}, "fixture.owner", record)
    assert sealed.original_identity == record
    assert sealed.canonical_identity == canonical
    assert sealed.custody_ref == %{"provider" => "fixture.owner", "identity_sha256" => digest}
    refute Map.has_key?(sealed.original_identity, "namespace_id")

    changed =
      Snakepit.Custody.seal_identity(%{}, "fixture.owner", %{
        record
        | "generation" => String.duplicate("8", 32)
      })

    refute changed.custody_ref == sealed.custody_ref

    assert Snakepit.Custody.seal_identity(
             %{},
             "fixture.owner",
             Map.new(Enum.reverse(Map.to_list(record)))
           ) == sealed

    for field <- ~w(owner_id generation obligation_id) do
      changed =
        Snakepit.Custody.seal_identity(
          %{},
          "fixture.owner",
          Map.put(record, field, String.duplicate("9", 32))
        )

      refute changed.custody_ref == sealed.custody_ref
    end
  end

  test "blocked admission preserves protected control and holds its single worker through result and DOWN" do
    parent = self()

    policy = fn request, authority, access ->
      send(parent, {:policy_entered, self()})

      receive do
        {:observed_result, endpoint, ref} ->
          send(endpoint, {ref, {:error, Snakepit.Core.Error.new(:admission_denied)}})
          send(parent, :policy_result_sent)
      end

      receive do
        :finish_policy -> F.policy("fixture").(request, authority, access)
      end
    end

    {endpoint, book} = F.endpoint(admission_policy: policy)
    {:ok, subscription, ^endpoint, initial} = Endpoint.subscribe(endpoint, self())

    caller =
      Task.async(fn -> Endpoint.invoke(endpoint, F.request("echo", "never dispatched", 100)) end)

    assert_receive {:policy_entered, worker}, 1000
    assert Endpoint.status(endpoint).description.admission == :busy
    assert {:error, %{code: :busy}} = Endpoint.reconnect(endpoint)
    assert %{status: status} = Task.await(caller, 1000)
    assert status in [:unknown, :rejected]
    pending = :sys.get_state(endpoint).preparation
    assert pending.task.pid == worker and Process.alive?(worker)
    send(worker, {:observed_result, endpoint, pending.task.ref})
    assert_receive :policy_result_sent
    assert :sys.get_state(endpoint).preparation != nil
    assert Process.alive?(worker)
    assert %{status: :rejected, error: %{code: :busy}} = Endpoint.invoke(endpoint, F.request())
    assert F.history(book) == []
    send(worker, :finish_policy)
    assert_receive {:snakepit_eligibility, ^subscription, %{observed_seq: sequence}}, 1000
    assert sequence > initial.observed_seq
    assert :sys.get_state(endpoint).preparation == nil
    assert F.history(book) == []
    refute_received {:foundation_effect, _, _}
    refute_received {:policy_entered, _}
  end

  test "caller loss and a changed authority fence cannot turn old preparation into dispatch" do
    for cause <- [:caller_down, :changed_fence] do
      parent = self()

      policy = fn request, authority, access ->
        send(parent, {:policy_entered, self()})

        receive do
          :approve -> F.policy("fixture").(request, authority, access)
        end
      end

      {endpoint, book} = F.endpoint(admission_policy: policy)
      {:ok, subscription, ^endpoint, _} = Endpoint.subscribe(endpoint, self())

      caller =
        spawn(fn -> send(parent, {:caller_result, Endpoint.invoke(endpoint, F.request())}) end)

      assert_receive {:policy_entered, worker}, 1000

      if cause == :caller_down do
        monitor = Process.monitor(caller)
        Process.exit(caller, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
      else
        :sys.replace_state(endpoint, fn state ->
          %{state | identity: %{state.identity | authority_epoch: F.id()}}
        end)
      end

      assert Process.alive?(worker) and :sys.get_state(endpoint).preparation != nil
      send(worker, :approve)
      assert_receive {:snakepit_eligibility, ^subscription, _}, 1000
      assert :sys.get_state(endpoint).preparation == nil
      if cause == :changed_fence, do: assert_receive({:caller_result, %{status: :rejected}}, 1000)
      assert F.history(book) == []
      refute_received {:foundation_effect, _, _}
    end
  end
end
