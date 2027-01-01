defmodule Snakepit.Sub.Independent.ProtocolTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.Trace
  alias Snakepit.Sub.Independent.Protocol, as: Custody

  test "serial custody context preserves IDs without leaking trace metadata" do
    trace = %Trace{
      trace_id: String.duplicate("ab", 16),
      span_id: String.duplicate("cd", 8),
      parent_span_id: String.duplicate("ef", 8),
      metadata: %{"label" => "original"}
    }

    assert {:ok,
            %{
              trace_id: :binary.copy(<<0xAB>>, 16),
              span_id: :binary.copy(<<0xCD>>, 8),
              parent_span_id: :binary.copy(<<0xEF>>, 8)
            }} == Custody.trace_context(trace)

    assert {:ok, %{parent_span_id: nil}} = Custody.trace_context(%{trace | parent_span_id: nil})
    assert {:ok, nil} = Custody.trace_context(nil)

    for invalid <- [
          %{trace | trace_id: "label"},
          %{trace | trace_id: String.duplicate("0", 32)},
          %{trace | span_id: String.upcase(trace.span_id)},
          %{trace | parent_span_id: "invalid"}
        ] do
      assert {:error, %{code: :invalid_trace}} = Custody.trace_context(invalid)
    end
  end

  test "only exact authoritative START refusal can prove no acquisition" do
    operation = <<1::128>>

    error = %{
      code: :spawn_failed,
      stage: :start,
      retry: :never,
      operation_id: operation,
      detail: %{
        "operation" => Base.encode16(operation, case: :lower),
        "outcome" => "no_execution",
        "reason" => "no_root_acquired"
      }
    }

    assert Custody.effect(error) == :not_applied
    assert Custody.effect(put_in(error, [:detail, "outcome"], "acquired")) == :possible

    assert Custody.effect(put_in(error, [:detail, "operation"], String.duplicate("f", 32))) ==
             :possible

    failure = Custody.failure(error, :not_applied, [], nil)
    assert failure.reason.details["native_reason"] == "no_root_acquired"
    assert failure.reason.details["operation_id"] == Base.encode16(operation, case: :lower)
  end

  test "terminal proof retains identity and read replies cannot exceed the submitted bound" do
    facts = %{identity: %{id: <<1::128>>, incarnation: <<2::128>>}}

    final = %{
      id: <<1::128>>,
      incarnation: <<2::128>>,
      cleanup: {:confirmed, :group},
      containment_actual: :group
    }

    assert {:ok, :final, ^final} = Custody.result({:wait, :final}, {:ok, final}, facts)

    assert :error =
             Custody.result({:wait, :final}, {:ok, %{final | incarnation: <<3::128>>}}, facts)

    read = %{channel: :stdout, cursor: 0, next_cursor: 2, data: "xx", eof?: false, gap: nil}
    assert :error = Custody.result({:read, :stdout, 0, 1}, {:ok, read}, facts)
  end

  test "custody-only status retains absent native streams without inventing captured outputs" do
    identity = %{id: <<1::128>>, incarnation: <<2::128>>}

    status = %{
      id: identity.id,
      incarnation: identity.incarnation,
      freshness: :authoritative,
      streams: %{}
    }

    assert {:ok, %{stdout: nil, stderr: nil, interaction: :custody_only}} =
             Custody.facts(status, identity, :custody_only)

    assert :error = Custody.facts(status, identity, :managed)
    assert :error = Custody.facts(status, identity, :hybrid)

    captured =
      put_in(status, [:streams], %{
        "stdout" => %{"next" => "0", "ack" => "0"},
        "stderr" => %{"next" => "0", "ack" => "0"}
      })

    assert :error = Custody.facts(captured, identity, :custody_only)

    assert {:ok, %{stdout: %{next: 0}, stderr: %{next: 0}}} =
             Custody.facts(captured, identity, :hybrid)
  end

  test "native truncation is exactly a terminal zero-advance receipt" do
    for channel <- [:stdout, :stderr], reason <- [:drain_timeout, :read_failure] do
      command = {:read, channel, 0, 100}

      read = %{
        channel: channel,
        cursor: 0,
        next_cursor: 0,
        data: "",
        eof?: true,
        gap: nil,
        truncation: reason
      }

      assert {:ok, :read, ^read} = Custody.result(command, {:ok, read}, %{})
      assert :error = Custody.result(command, {:ok, %{read | eof?: false}}, %{})
      assert :error = Custody.result(command, {:ok, %{read | next_cursor: 1}}, %{})
      assert :error = Custody.result(command, {:ok, %{read | data: "x"}}, %{})
    end
  end
end
