defmodule Snakepit.IngressConfigurationTest do
  use ExUnit.Case, async: true

  alias Snakepit.Core.{
    Catalog,
    Definition,
    Operation,
    OperationRef,
    Outcome,
    Request,
    Target,
    Trace
  }

  test "referenced native ingress is refused before target resolution" do
    request = %Request{
      request_id: "request",
      attempt_id: "attempt",
      budget_ms: 100,
      trace: %Trace{trace_id: "trace", span_id: "span"},
      operation: %Operation{
        namespace: "example",
        name: "native",
        payload: nil,
        ref: OperationRef.new("operation", "interface")
      }
    }

    assert %Outcome{status: :rejected, error: %{code: :unapproved_dispatch}} =
             Snakepit.Executor.invoke(:not_a_target, request, [])
  end

  test "unavailable optional implementations fail before child startup" do
    target = %Target{authority_id: "host", selector: {:worker, "external"}}

    for implementation <- [DoesNotExist, String] do
      assert_raise ArgumentError, ~r/unavailable or unsupported/, fn ->
        Snakepit.Config.validate!(
          pools: [[id: "pool", workers: [target], implementation: implementation]]
        )
      end
    end

    assert :ok = Snakepit.Config.validate!(workers: [], pools: [])
  end

  test "runtime catalog pins compare bindings as well as references" do
    ref = OperationRef.new("operation", "interface")

    definition = %Definition{
      ref: ref,
      binding_id: "one",
      adapter: __MODULE__,
      spec: %{},
      result: :copy
    }

    {:ok, first} = Catalog.new("catalog", "deployment-one", [definition])

    {:ok, conflict} =
      Catalog.new("catalog", "deployment-two", [%{definition | binding_id: "two"}])

    assert_raise ArgumentError, ~r/conflicting catalog binding/, fn ->
      Snakepit.Runtime.Children.init(
        workers: [[id: "one", catalog: first], [id: "two", catalog: conflict]]
      )
    end

    {:ok, replica} = Catalog.new("catalog", "deployment-two", [definition])

    assert {:ok, {_, children}} =
             Snakepit.Runtime.Children.init(
               workers: [[id: "one", catalog: first], [id: "two", catalog: replica]]
             )

    assert length(children) == 2
  end
end
