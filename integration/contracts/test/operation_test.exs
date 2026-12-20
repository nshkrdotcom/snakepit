defmodule Reference.OperationTest do
  use ExUnit.Case, async: true
  @moduletag :consumer
  alias Snakepit.Core.{Operation, Outcome, Request, Target, Trace}

  defmodule Copy do
    @behaviour Snakepit.Core.Executor
    def invoke(_, %{requirements: nil, scope: nil} = request, _) do
      Outcome.completed(request, request.operation.payload)
    end
    def invoke(_, request, _), do: Outcome.rejected(request, :requirements_unsatisfied)
  end

  test "a copied operation needs no endpoint and preserves correlation" do
    target = %Target{authority_id: "host", selector: {:backend, "copy"}}
    request = %Request{request_id: "r", attempt_id: "a", budget_ms: 500,
      trace: %Trace{trace_id: "t", span_id: "s"},
      operation: %Operation{namespace: "example", name: "copy", payload: 42}}
    assert {:ok, client} = Snakepit.Lite.bind(target, Copy)
    result = Snakepit.Lite.invoke(client, request)
    assert %Outcome{status: :completed, value: 42, worker: nil} = result
    assert Outcome.valid_for?(result, request)
    assert :ok = Snakepit.Lite.stop(client)
  end

  test "same remote contract, independent authority, deployment and isolation decisions" do
    alias Snakepit.Core.{Admission, Requirements}
    authority = %{"authority_id" => "remote", "authority_epoch" => "e1"}
    ref = Snakepit.Core.OperationRef.new("read", "typed")
    request = %Request{request_id: "r", attempt_id: "a", budget_ms: 500,
      trace: %Trace{trace_id: "t", span_id: "s"}, requirements: %Requirements{isolation: :external},
      operation: %Operation{namespace: "example", name: "read", payload: 42, ref: ref}}
    facts = %Admission.Evidence{authority: authority, deployment_id: "release",
      isolation: :external, interfaces: [ref, Snakepit.Core.OperationRef.new("read", "another")]}
    grant = %Admission.Grant{authority: authority, deployment_id: "release", request: request}
    assert :ok = Admission.check(request, authority, facts, grant)
    for invalid <- [nil, %{grant | deployment_id: "another"}, %{grant | request: nil}] do
      assert {:error, _} = Admission.check(request, authority, facts, invalid)
    end
    assert {:error, _} = Admission.check(request, authority, %{facts | isolation: :embedded}, grant)
    # Membership is over pairs. Independently matching each half is insufficient.
    crossed = [Snakepit.Core.OperationRef.new("read", "different"),
               Snakepit.Core.OperationRef.new("write", "typed")]
    for invalid <- [[], crossed] do
      assert {:error, _} = Admission.check(request, authority, %{facts | interfaces: invalid}, grant)
    end
    assert {:error, _} = Admission.check(request, %{authority | "authority_epoch" => "e2"}, facts, grant)
    changed = %{request | operation: %{request.operation | payload: 43}}
    assert {:error, _} = Admission.check(changed, authority, facts, grant)
  end
end
