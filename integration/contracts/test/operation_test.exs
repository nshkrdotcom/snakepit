defmodule Reference.OperationTest do
  use ExUnit.Case, async: true
  @moduletag :consumer
  alias Snakepit.Core.{
    Deployment,
    Executor,
    Operation,
    OperationRef,
    Outcome,
    Request,
    Target,
    Trace
  }

  defmodule Copy do
    @behaviour Executor
    def invoke(_, %{requirements: nil, scope: nil} = request, _) do
      Outcome.completed(request, request.operation.payload)
    end

    def invoke(_, request, _), do: Outcome.rejected(request, :requirements_unsatisfied)
  end

  test "a copied operation needs no endpoint and preserves correlation" do
    target = %Target{authority_id: "host", selector: {:backend, "copy"}}

    request = %Request{
      request_id: "r",
      attempt_id: "a",
      budget_ms: 500,
      trace: %Trace{trace_id: "t", span_id: "s"},
      operation: %Operation{namespace: "example", name: "copy", payload: 42}
    }

    :ok = Executor.check(Copy.module_info(:exports), :invoke)
    result = Copy.invoke(target, request, [])
    assert %Outcome{status: :completed, value: 42, worker: nil} = result
    assert Outcome.valid_for?(result, request)

    refute Enum.any?(Application.loaded_applications(), fn {app, _, _} ->
             app in [:sub, :snakepit_pool, :snakepit_runtime]
           end)
  end

  test "same remote contract, independent authority, deployment and isolation decisions" do
    alias Snakepit.Core.{Admission, Requirements}
    authority = %{"authority_id" => "remote", "authority_epoch" => "e1"}
    ref = OperationRef.new("read", "2259e961582c9ae17235db655c751ddb198605c3bea788a4170a8baa3511c614")

    request = %Request{
      request_id: "r",
      attempt_id: "a",
      budget_ms: 500,
      trace: %Trace{trace_id: "t", span_id: "s"},
      requirements: %Requirements{isolation: :external},
      operation: %Snakepit.Core.Invocation{ref: ref, input: %{"value" => 42}}
    }

    facts = %Admission.Evidence{
      authority: authority,
      deployment_id: "release",
      isolation: :external,
      bindings: %{ref => "rs", OperationRef.new("read", "ae448ac86c4e8e4dec645729708ef41873ae79c6dff84eff73360989487f08e5") => "py"}
    }

    principal = %Snakepit.Core.Principal{
      kind: :authenticated,
      subject: "alice",
      delegation_id: "scope-1"
    }

    dispatch = %Operation{namespace: "example", name: "read", payload: 42, ref: ref}

    access = %Admission.Access{
      principal: principal,
      dispatch: dispatch,
      binding_id: "rs",
      deployment_id: "release",
      catalog_id: "exports"
    }

    grant = %Admission.Grant{
      authority: authority,
      deployment_id: "release",
      request: request,
      access: access
    }

    assert :ok = Admission.check(request, authority, access, facts, grant)

    for invalid <- [
          nil,
          %{grant | access: %{access | binding_id: "py"}},
          %{grant | deployment_id: "another"},
          %{grant | request: nil}
        ] do
      assert {:error, _} = Admission.check(request, authority, access, facts, invalid)
    end

    assert {:error, _} =
             Admission.check(request, authority, access, %{facts | isolation: :embedded}, grant)

    for crossed <- [
          %{access | principal: %{principal | subject: "bob"}},
          %{access | dispatch: %{dispatch | name: "write"}}
        ] do
      assert {:error, _} = Admission.check(request, authority, crossed, facts, grant)
    end

    assert {:error, _} = Request.ingress(%{request | operation: dispatch})
    # Membership is over pairs. Independently matching each half is insufficient.
    crossed = [
      OperationRef.new("read", "9d6f965ac832e40a5df6c06afe983e3b449c07b843ff51ce76204de05c690d11"),
      OperationRef.new("write", "2259e961582c9ae17235db655c751ddb198605c3bea788a4170a8baa3511c614")
    ]

    for invalid <- [[], crossed] do
      assert {:error, _} =
               Admission.check(
                 request,
                 authority,
                 access,
                 %{facts | bindings: Map.new(invalid, &{&1, "rs"})},
                 grant
               )
    end

    assert {:error, _} =
             Admission.check(
               request,
               %{authority | "authority_epoch" => "e2"},
               access,
               facts,
               grant
             )

    changed = %{request | operation: %{request.operation | input: %{"value" => 43}}}
    assert {:error, _} = Admission.check(changed, authority, access, facts, grant)
  end

  test "a new channel composes by guarantees without registering a technology in Core" do
    alias Snakepit.Core.Deployment.{Custody, Transport}

    channel = %Transport{
      id: :example_channel,
      shape: :endpoint,
      requires: [:private_link],
      resources: [],
      representations: [:copy]
    }

    provider = %Custody{
      id: :example_owner,
      driver: :owner,
      provides: [:private_link],
      isolation: :external
    }

    assert {:ok, %{shape: :endpoint}} =
             Deployment.plan("example", "local", channel, provider, %{})

    for needs <- [%{resources: [:scope]}, %{representations: [:shared]}, %{isolation: :embedded}] do
      assert {:error, _} =
               Deployment.plan("example", "local", channel, provider, needs)
    end

    assert {:error, _} =
             Deployment.plan(
               "example",
               "local",
               channel,
               %{provider | provides: []},
               %{}
             )
  end
end
