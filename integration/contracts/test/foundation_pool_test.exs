Code.require_file("../../../core/snakepit/test/protected_effects_test.exs", __DIR__)

if System.get_env("SNAKEPIT_RUNTIME_QUALIFICATION") == "1" do
  Code.require_file("../../../core/snakepit_runtime/test/test_helper.exs", __DIR__)
  Code.require_file("../../../core/snakepit_runtime/test/lifecycle_test.exs", __DIR__)
  Code.require_file("../../../core/snakepit_runtime/test/composition_test.exs", __DIR__)
  Code.require_file("../../../core/snakepit_pool/test/test_helper.exs", __DIR__)
  Code.require_file("../../../core/snakepit_pool/test/subscription_effects_test.exs", __DIR__)
end

defmodule Foundation.PoolTest do
  use ExUnit.Case, async: true
  alias Snakepit.Worker.Endpoint
  alias Foundation.Support, as: F

  test "new current domain preserves old physical obligation while copied current work remains eligible" do
    [old, fresh] = Enum.map(1..2, fn _ -> F.id() end)
    incarnations = start_supervised!({Agent, fn -> [old, fresh] end})
    {endpoint, book} = F.endpoint(incarnation_source: incarnations)
    assert %{status: :unknown} = Endpoint.invoke(endpoint, F.request("drop"))
    assert_receive {:foundation_effect, _, _}
    assert Endpoint.status(endpoint).unresolved_cleanup_count == 1
    assert :ok = Endpoint.reconnect(endpoint)
    assert Endpoint.status(endpoint).identity.incarnation_id == fresh
    assert Endpoint.status(endpoint).unresolved_cleanup_count == 1

    assert %{status: :completed, value: "independent current"} =
             Endpoint.invoke(endpoint, F.request("echo", "independent current"))

    assert Endpoint.status(endpoint).unresolved_cleanup_count == 1
    assert length(F.history(book)) == 2
  end

  test "current plus one unresolved domain refuses third before provider creation" do
    identities = Enum.map(1..3, fn _ -> F.id() end)
    incarnations = start_supervised!({Agent, fn -> identities end})
    {endpoint, book} = F.endpoint(incarnation_source: incarnations)
    assert %{status: :unknown} = Endpoint.invoke(endpoint, F.request("drop"))
    assert :ok = Endpoint.reconnect(endpoint)
    assert %{status: :unknown} = Endpoint.invoke(endpoint, F.request("drop"))
    assert Endpoint.status(endpoint).unresolved_cleanup_count == 2
    assert {:error, %{code: :prior_domain_unresolved}} = Endpoint.reconnect(endpoint)
    assert Agent.get(incarnations, & &1) == [List.last(identities)]
    assert length(F.history(book)) == 2
  end

  test "one uncertain member does not consume a separately owned sibling's capacity" do
    {lost, lost_book} = F.endpoint()
    {sibling, sibling_book} = F.endpoint()
    assert %{status: :unknown} = Endpoint.invoke(lost, F.request("drop"))
    assert %{status: :completed, value: 9} = Endpoint.invoke(sibling, F.request("echo", 9))
    assert length(F.history(lost_book)) == 1
    assert length(F.history(sibling_book)) == 1
    assert Endpoint.status(lost).unresolved_cleanup_count == 1
    assert Endpoint.status(sibling).unresolved_cleanup_count == 0
  end

  defp indebted(options \\ []) do
    identities = Enum.map(1..3, fn _ -> F.id() end)
    incarnations = start_supervised!({Agent, fn -> identities end}, id: make_ref())
    {endpoint, book} = F.endpoint([incarnation_source: incarnations] ++ options)
    original = :sys.get_state(endpoint).application_fence
    assert %{status: :unknown} = Endpoint.invoke(endpoint, F.request("drop"))
    assert :ok = Endpoint.reconnect(endpoint)
    {endpoint, book, original, identities}
  end

  test "wrong fence, current principal, missing verifier and insufficient receipt retain original debt" do
    principal =
      start_supervised!({Agent, fn -> Snakepit.Core.Principal.local() end}, id: make_ref())

    parent = self()

    verifier = fn original, evidence, subject ->
      if subject == Snakepit.Core.Principal.local() do
        send(parent, {:reclamation_verified, original.fence})

        if evidence == %{"receipt" => "gone"} and
             original.release_predicate == :authenticated_external_reclamation,
           do: :complete,
           else: {:error, %Snakepit.Core.Error{code: :cleanup_unconfirmed}}
      else
        {:error, %Snakepit.Core.Error{code: :admission_denied}}
      end
    end

    {endpoint, _, original, _} =
      indebted(
        cleanup_verifier: verifier,
        principal_resolver: fn _ -> {:ok, Agent.get(principal, & &1)} end
      )

    assert {:error, _} =
             Endpoint.reconcile_cleanup(endpoint, Map.put(original, "domain_epoch", F.id()), %{
               "receipt" => "gone"
             })

    refute_received {:reclamation_verified, _}

    Agent.update(principal, fn _ ->
      %Snakepit.Core.Principal{kind: :authenticated, subject: "other-owner"}
    end)

    assert {:error, _} = Endpoint.reconcile_cleanup(endpoint, original, %{"receipt" => "gone"})
    refute_received {:reclamation_verified, _}
    Agent.update(principal, fn _ -> Snakepit.Core.Principal.local() end)
    assert {:error, _} = Endpoint.reconcile_cleanup(endpoint, original, %{"receipt" => "timeout"})
    assert_receive {:reclamation_verified, ^original}
    assert Endpoint.status(endpoint).unresolved_cleanup_count == 1

    assert {:error, %{code: :invalid_cleanup_evidence}} =
             Endpoint.reconcile_cleanup(endpoint, original, %{
               "oversize" => String.duplicate("x", 4097)
             })

    {without_verifier, _, original2, _} = indebted()

    assert {:error, _} =
             Endpoint.reconcile_cleanup(without_verifier, original2, %{"receipt" => "gone"})

    assert Endpoint.status(without_verifier).unresolved_cleanup_count == 1
  end

  test "sufficient original release permits a third incarnation while preserving current uncertainty" do
    verifier = fn original, evidence, subject ->
      if subject == Snakepit.Core.Principal.local() and evidence["fence"] == original.fence and
           evidence["receipt"] == "gone" and original.original_provider_evidence == nil,
         do: :complete,
         else: {:error, %Snakepit.Core.Error{code: :cleanup_unconfirmed}}
    end

    {endpoint, book, original, [_, second, third]} = indebted(cleanup_verifier: verifier)
    assert %{status: :unknown} = Endpoint.invoke(endpoint, F.request("drop"))
    snapshot = :sys.get_state(endpoint).recent_attempt
    assert Endpoint.status(endpoint).unresolved_cleanup_count == 2

    assert :ok =
             Endpoint.reconcile_cleanup(endpoint, original, %{
               "fence" => original,
               "receipt" => "gone"
             })

    assert Endpoint.status(endpoint).unresolved_cleanup_count == 1
    assert :sys.get_state(endpoint).recent_attempt == snapshot
    assert :ok = Endpoint.reconnect(endpoint)
    assert Endpoint.status(endpoint).identity.incarnation_id == third
    assert :sys.get_state(endpoint).prior_domain_debt.identity.incarnation_id == second
    assert Endpoint.status(endpoint).unresolved_cleanup_count == 1

    assert {:error, _} =
             Endpoint.reconcile_cleanup(endpoint, original, %{
               "fence" => original,
               "receipt" => "gone"
             })

    assert length(F.history(book)) == 2
  end

  test "verifier timeout retains one charged task and inlet until actual late completion" do
    parent = self()

    verifier = fn original, _, subject ->
      if subject == Snakepit.Core.Principal.local() do
        send(parent, {:verifier_blocked, self(), original.fence})

        receive do
          {:observe_result_before_down, endpoint, ref} ->
            # Controlled owner-event cut: the original task remains blocked
            # after its finite result is observed. Result alone cannot release.
            send(endpoint, {ref, :complete})
            send(parent, :reclamation_result_observed)
        end

        receive do
          {:reclamation_complete, fence} when fence == original.fence -> :complete
        end
      else
        {:error, %Snakepit.Core.Error{code: :admission_denied}}
      end
    end

    {endpoint, book, original, _} =
      indebted(cleanup_verifier: verifier, cleanup_verification_ms: 100)

    {:ok, token, ^endpoint, _} = Endpoint.subscribe(endpoint, self())

    caller =
      Task.async(fn ->
        Endpoint.reconcile_cleanup(endpoint, original, %{"receipt" => "pending"})
      end)

    assert_receive {:verifier_blocked, worker, ^original}
    assert {:error, %{code: :cleanup_unconfirmed}} = Task.await(caller)
    assert Process.alive?(worker)
    pending = :sys.get_state(endpoint).cleanup_reconciliation
    assert pending.task.pid == worker
    send(worker, {:observe_result_before_down, endpoint, pending.task.ref})
    assert_receive :reclamation_result_observed
    assert :sys.get_state(endpoint).cleanup_reconciliation.verdict == :complete
    assert Process.alive?(worker)
    assert Endpoint.status(endpoint).unresolved_cleanup_count == 1

    assert {:error, %{code: :cleanup_pending}} =
             Endpoint.reconcile_cleanup(endpoint, original, %{"receipt" => "second"})

    assert %{status: :completed, value: "independent"} =
             Endpoint.invoke(endpoint, F.request("echo", "independent"))

    send(worker, {:reclamation_complete, original})
    assert_receive {:snakepit_eligibility, ^token, %{unresolved_cleanup_count: 0}}
    assert :sys.get_state(endpoint).cleanup_reconciliation == nil
    assert Endpoint.status(endpoint).unresolved_cleanup_count == 0
    assert length(F.history(book)) == 2
    caller_ref = caller.ref
    refute_received {^caller_ref, _}
  end
end
