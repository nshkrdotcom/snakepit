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
end
