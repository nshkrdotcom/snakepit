defmodule Snakepit.Core.GuestMessageTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{GuestMessage, Outcome, Request, Operation, Trace, Value}

  defp request do
    %Request{
      request_id: String.duplicate("1", 32),
      attempt_id: String.duplicate("2", 32),
      budget_ms: 1000,
      trace: %Trace{trace_id: String.duplicate("3", 32), span_id: String.duplicate("4", 16)},
      operation: %Operation{namespace: "example", name: "echo", payload: nil}
    }
  end

  test "extension retains the exact neutral grammar and nested bytes" do
    value = %Value.Extension{
      namespace: "example",
      name: "payload",
      value: %Value.Bytes{data: <<0, 255>>}
    }

    wire = GuestMessage.value(value)
    assert Map.keys(wire) |> Enum.sort() == ~w(name namespace type value)
    assert wire["type"] == "extension"
    assert {:ok, ^value} = GuestMessage.unwrap(wire)
    assert :error = GuestMessage.unwrap(Map.put(wire, "unexpected", true))
    assert :error = GuestMessage.unwrap(%{wire | "namespace" => ""})
  end

  test "completed invalid conversion preserves message and assessment" do
    r = request()
    sent = GuestMessage.invocation(r, r.operation, 1000)

    out =
      Map.take(sent, ~w(request_id attempt_id trace))
      |> Map.merge(%{
        "status" => "completed",
        "worker" => nil,
        "value" => %{"type" => "null"},
        "error" => %{
          "code" => "invalid_foreign_result",
          "message" => "not finite",
          "details" => GuestMessage.value(%{})
        },
        "result_validity" => "unchecked",
        "resource_safety" => "unassessed"
      })

    assert %Outcome{
             status: :completed,
             result_validity: :invalid,
             resource_safety: :quarantine,
             error: %{code: :invalid_foreign_result, message: "not finite"}
           } = GuestMessage.settle(r, nil, sent, out)

    assert :error =
             GuestMessage.settle(
               r,
               nil,
               sent,
               put_in(out, ["error", "details"], GuestMessage.value([]))
             )
  end

  test "error details are portable maps without handles and messages are UTF-8" do
    r = request()

    assert {:error, _} =
             Outcome.validate(
               Outcome.failed(r, Snakepit.Core.Error.new("foreign_error", <<255>>, %{}))
             )

    assert {:error, _} =
             Outcome.validate(
               Outcome.failed(r, Snakepit.Core.Error.new("foreign_error", "message", []))
             )
  end
end
