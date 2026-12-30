defmodule Snakepit.Sub.Independent.CustodyAdapterTest do
  use ExUnit.Case, async: true
  alias Snakepit.Sub.Independent

  test "reject invalid custody before reserving a record" do
    client = %SubInd.Client{route: %{profiles: %{"guest" => "pin"}}, host: "host", provider: nil}

    c = %{
      client: client,
      namespace: <<1::128>>,
      containment: :strong,
      profile: "guest",
      record: Path.expand("unused")
    }

    assert Independent.valid?(c)

    for invalid <- [
          %{c | namespace: <<0::128>>},
          put_in(c.client.host, ""),
          %{c | profile: nil},
          %{c | profile: "other"}
        ] do
      assert {:error, %{code: :invalid_custody}} = Independent.launch(%{}, invalid)
    end
  end

  test "safe failure of a later command cannot erase an accepted prepare" do
    ticket = make_ref()
    acquire = make_ref()
    identity = %{id: <<1::128>>, incarnation: <<2::128>>, namespace: <<3::128>>, host: "original"}
    record = %{"raw" => "original bytes", "anchor" => %{"session_id" => "original"}}

    for phase <- [:connect, :start] do
      state = %{
        ticket: ticket,
        phase: phase,
        prepared?: true,
        acquire: acquire,
        identity: identity,
        record: record,
        profile: nil
      }

      error = %{
        code: :timeout,
        stage: :attach,
        retry: :safe,
        operation_id: <<4::128>>,
        detail: %{}
      }

      assert {next, [{:failed, ^acquire, failure}]} =
               Independent.message(state, {:sub_reply, ticket, {:error, error}})

      assert failure.effect == :possible
      assert failure.identity == identity
      assert next.record == record and next.prepared?
    end
  end

  test "stop before prepare returns only definitive original no-acquisition" do
    ticket = make_ref()
    acquire = make_ref()

    state = %{
      ticket: ticket,
      phase: :plan,
      stopping: true,
      prepared?: false,
      acquire: acquire,
      identity: nil,
      record: nil
    }

    assert {next, [{:failed, ^acquire, failure}]} =
             Independent.message(state, {:sub_reply, ticket, :late_plan})

    assert failure.effect == :not_applied
    assert next.ticket == nil
  end
end
