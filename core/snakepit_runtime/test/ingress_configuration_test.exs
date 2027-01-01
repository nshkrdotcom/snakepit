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

  alias Snakepit.Runtime.Children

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
        ref:
          OperationRef.new(
            "operation",
            "c796d37c6d491e8f0c6e9b83eed34c15c0f377f9f0f3cbb3216fbbf776da6325"
          )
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
    ref =
      OperationRef.new(
        "operation",
        "c796d37c6d491e8f0c6e9b83eed34c15c0f377f9f0f3cbb3216fbbf776da6325"
      )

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

    deadline = System.monotonic_time(:millisecond) + 5000

    init = fn workers ->
      Children.init(
        workers ++
          [startup_attempt: %{owner: self(), deadline: deadline}, startup_deadline: deadline]
      )
    end

    assert_raise ArgumentError, ~r/conflicting catalog binding/, fn ->
      init.(workers: [[id: "one", catalog: first], [id: "two", catalog: conflict]])
    end

    {:ok, replica} = Catalog.new("catalog", "deployment-two", [definition])

    assert {:ok, {_, children}} =
             init.(workers: [[id: "one", catalog: first], [id: "two", catalog: replica]])

    assert length(children) == 2
  end
end
