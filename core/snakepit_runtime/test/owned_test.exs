defmodule Snakepit.Worker.OwnedTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Error, Outcome}
  alias Snakepit.Worker.{Endpoint, Lifecycle, Owned}

  defp fixture_policy do
    fn request, authority, access ->
      alias Snakepit.Core.{Admission, Principal}

      approved =
        (access.dispatch.namespace == "example" and access.dispatch.name in ~w(echo)) or
          (access.dispatch.namespace == "snakepit.resource" and
             access.dispatch.name in ~w(open_scope close_scope release_handles))

      if access.principal == Principal.local() and approved do
        {:ok,
         %Admission.Evidence{
           authority: authority,
           deployment_id: "approved-fixture",
           bindings: %{},
           isolation: :external
         },
         %Admission.Grant{
           authority: authority,
           deployment_id: "approved-fixture",
           request: request,
           access: access
         }}
      else
        {:error, Snakepit.Core.Error.new(:admission_denied)}
      end
    end
  end

  defmodule Provider do
    import Kernel, except: [inspect: 2]
    @behaviour Snakepit.Worker.Lifecycle.Provider
    def reconcile(_opts), do: :ok

    def persist_intent(intent, opts),
      do: Agent.update(opts[:store], &Map.put_new(&1, :intent, intent))

    def inspect(intent, opts) do
      workload = Agent.get(opts[:store], & &1.workload)
      send(opts[:test], {:inspected, intent, workload})
      {:ok, workload}
    end

    def launch(_, opts) do
      incarnation =
        Agent.get_and_update(opts[:store], fn state ->
          next = state.generation + 1
          receipt = "incarnation-#{next}"
          {receipt, %{state | generation: next, workload: {:present, receipt}}}
        end)

      send(opts[:test], {:launched, incarnation})

      if Agent.get(opts[:store], &Map.get(&1, :lose_receipt, false)),
        do: {:error, Error.new(:launch_receipt_lost)},
        else: {:ok, incarnation}
    end

    def reclaim(intent, receipt, reason, opts) do
      send(opts[:test], {:reclaim_attempt, intent, receipt, reason})

      if Agent.get(opts[:store], &Map.get(&1, :proof, true)) do
        Agent.update(opts[:store], &%{&1 | workload: :absent})
        send(opts[:test], {:proved_gone, receipt})
        {:ok, :gone}
      else
        {:error, Error.new(:reclamation_unproven)}
      end
    end
  end

  defmodule FailingBinding do
    @behaviour Snakepit.Core.Binding
    def connect_owned(opts, _proof), do: connect(opts)

    def connect(opts) do
      send(opts[:test], :connection_failed)
      {:error, Error.new(:connect_failed)}
    end

    def execute(_, request), do: Outcome.completed(request, nil)
    def disconnect(_), do: :ok
  end

  defmodule Binding do
    @behaviour Snakepit.Core.Binding
    # Fixture provider and binding share the same in-memory containment model.
    def connect_owned(opts, proof) when is_binary(proof) and byte_size(proof) == 32 do
      {:ok, connection, hello} = connect(opts)
      {:ok, connection, Map.put(hello, :launch_verified, true)}
    end

    def connect(opts) do
      {:present, incarnation} = Agent.get(opts[:store], & &1.workload)
      send(opts[:test], {:connected, incarnation})

      {:ok, opts,
       %{
         worker_id: "owned-worker",
         incarnation_id: incarnation,
         capabilities: %{
           "serial" => true,
           "resources" => true,
           "capability_schema" => "snakepit.capabilities/1",
           "operations" => %{"example" => true, "snakepit.resource" => true}
         }
       }}
    end

    def execute(_, request), do: Outcome.completed(request, nil)
    def disconnect(_), do: :ok
  end

  test "custodian loss restarts only its endpoint pair after proving old workload gone" do
    registry = __MODULE__.Registry
    start_supervised!({Registry, keys: :unique, name: registry})
    store = start_supervised!({Agent, fn -> %{generation: 0, workload: :absent} end})
    custodian = {:via, Registry, {registry, :custodian}}
    endpoint = {:via, Registry, {registry, :endpoint}}

    supervisor =
      start_supervised!(
        {Owned,
         provider: Provider,
         intent: %{id: "owned-slot"},
         provider_options: [store: store, test: self()],
         custodian_name: custodian,
         endpoint: [
           name: endpoint,
           authority_id: "application",
           id: "owned-worker",
           admission_mode: :trusted_dynamic,
           admission_policy: fixture_policy(),
           binding: Binding,
           binding_options: [store: store, test: self()]
         ]}
      )

    assert_receive {:launched, "incarnation-1"}
    assert_receive {:connected, "incarnation-1"}

    assert {:error, %Snakepit.Core.Error{code: :owned_restart_required}} =
             Endpoint.reconnect(endpoint)

    before = Endpoint.status(endpoint).identity
    [{custodian_pid, _}] = Registry.lookup(registry, :custodian)
    Process.exit(custodian_pid, :kill)
    assert_receive {:proved_gone, "incarnation-1"}
    assert_receive {:launched, "incarnation-2"}
    assert_receive {:connected, "incarnation-2"}
    Supervisor.which_children(supervisor)
    after_restart = Endpoint.status(endpoint).identity
    assert after_restart.incarnation_id == "incarnation-2"
    assert after_restart.authority_epoch != before.authority_epoch
  end

  test "failed endpoint startup retains a live custodian until reclamation is proved" do
    registry = __MODULE__.FailedConnectionRegistry
    start_supervised!({Registry, keys: :unique, name: registry})

    store =
      start_supervised!({Agent, fn -> %{generation: 0, workload: :absent, proof: false} end})

    custodian = {:via, Registry, {registry, :custodian}}

    owned =
      start_supervised!(
        {Owned,
         provider: Provider,
         intent: %{id: "owned-slot"},
         provider_options: [store: store, test: self()],
         custodian_name: custodian,
         endpoint: [
           authority_id: "application",
           id: "owned-worker",
           admission_mode: :trusted_dynamic,
           admission_policy: fixture_policy(),
           binding: FailingBinding,
           binding_options: [test: self()]
         ]}
      )

    assert_receive {:launched, "incarnation-1"}
    assert_receive :connection_failed
    assert_receive {:reclaim_attempt, %{id: "owned-slot"}, "incarnation-1", _}
    assert :quarantined == LifecycleBarrier.await(custodian, :quarantined)
    [{custodian_pid, _}] = Registry.lookup(registry, :custodian)
    assert Process.alive?(custodian_pid)
    assert Process.alive?(owned)
    assert Lifecycle.status(custodian).capacity_owned
    assert Agent.get(store, & &1.workload) == {:present, "incarnation-1"}

    assert {:endpoint, unavailable, :worker, _} =
             Enum.find(Supervisor.which_children(owned), fn {id, _, _, _} -> id == :endpoint end)

    assert is_pid(unavailable) and Process.alive?(unavailable)
    assert %{eligibility: status, startup: %{settled: true}} = Endpoint.status(unavailable)
    assert status in [:unavailable, :quarantined]

    Agent.update(store, &%{&1 | proof: true})
    Lifecycle.retire(custodian, :retry_reclamation)
    assert_receive {:proved_gone, "incarnation-1"}
    assert :gone == LifecycleBarrier.await(custodian, :gone)
    refute Lifecycle.status(custodian).capacity_owned
    assert Agent.get(store, & &1.generation) == 1
    assert Process.alive?(owned)
  end

  test "a lost launch receipt is recovered by the original intent without starting an endpoint" do
    registry = __MODULE__.LostReceiptRegistry
    start_supervised!({Registry, keys: :unique, name: registry})

    store =
      start_supervised!(
        {Agent,
         fn ->
           %{generation: 0, workload: :absent, proof: false, lose_receipt: true}
         end}
      )

    custodian = {:via, Registry, {registry, :custodian}}
    intent = %{id: "original-intent"}

    owned =
      start_supervised!(
        {Owned,
         provider: Provider,
         intent: intent,
         provider_options: [store: store, test: self()],
         custodian_name: custodian,
         endpoint: [
           authority_id: "application",
           id: "owned-worker",
           admission_mode: :trusted_dynamic,
           admission_policy: fixture_policy(),
           binding: Binding,
           binding_options: [store: store, test: self()]
         ]}
      )

    assert_receive {:launched, "incarnation-1"}
    assert_receive {:inspected, ^intent, {:present, "incarnation-1"}}
    assert_receive {:reclaim_attempt, ^intent, "incarnation-1", _}
    assert :quarantined == LifecycleBarrier.await(custodian, :quarantined)
    assert Lifecycle.status(custodian).capacity_owned
    assert Process.alive?(owned)
    refute_received {:connected, _}
    assert Agent.get(store, & &1.workload) == {:present, "incarnation-1"}

    Agent.update(store, &%{&1 | proof: true})
    Lifecycle.retire(custodian, :retry_reclamation)
    assert_receive {:proved_gone, "incarnation-1"}
    assert :gone == LifecycleBarrier.await(custodian, :gone)
    assert Agent.get(store, & &1.generation) == 1
    refute_received {:connected, _}
  end
end
