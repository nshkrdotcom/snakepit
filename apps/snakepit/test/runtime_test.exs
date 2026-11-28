defmodule Snakepit.RuntimeTest do
  use ExUnit.Case, async: false
  alias Snakepit.Contract.{Error, Operation, Outcome, Request, Scope}

  setup do
    registry = __MODULE__.Names

    start_supervised!(
      {Snakepit.Runtime, registry: registry, authority: "node-a", pools: ["red", "blue"]}
    )

    %{red: Snakepit.Runtime.pool(registry, "red"), blue: Snakepit.Runtime.pool(registry, "blue")}
  end

  test "host-owned local runtime opens and closes a scope without starting a guest", %{red: red} do
    assert {:ok, %Scope{pool: "red"} = scope} = Snakepit.open_scope(red)
    assert :ok = Snakepit.close_scope(red, scope)
    assert {:error, %Error{code: :stale_scope}} = Snakepit.close_scope(red, scope)
  end

  test "production profile fails closed before allocation or dispatch", %{red: red} do
    request = %Request{
      id: "r",
      operation: %Operation{dialect: "probe", version: 1, opcode: "call", payload: nil},
      deadline_ms: Snakepit.monotonic_ms() + 1_000
    }

    assert %Outcome{status: :rejected, error: %Error{code: :not_implemented}} =
             Snakepit.submit(red, request)

    assert {:error, %Error{code: :not_implemented}} = Snakepit.Profiles.LocalOwned.reserve(%{})
    assert {:error, %Error{code: :not_implemented}} = Snakepit.Profiles.GRPC.connect(%{})
  end

  test "closed async admission cannot issue a ticket or leave a completion in the owner's mailbox",
       %{red: red} do
    ref = make_ref()
    send(self(), {:unrelated, ref})

    req = %Request{
      id: "async",
      operation: %Operation{dialect: "probe", version: 1, opcode: "call", payload: nil},
      deadline_ms: Snakepit.monotonic_ms() + 500
    }

    assert %Outcome{status: :rejected, error: %Error{code: :not_implemented}} =
             Snakepit.start_request(red, req)

    assert {:error, %Error{code: :unknown_request}} = Snakepit.cancel(red, req.id)
    assert_receive {:unrelated, ^ref}
  end

  test "a local ticket is never a wire value or an authority another caller can await", %{
    red: red
  } do
    ticket = %Snakepit.Contract.Ticket{
      server: GenServer.whereis(red),
      owner: self(),
      request_id: "r",
      pool_epoch: "e",
      deadline_ms: Snakepit.monotonic_ms() + 100,
      reply_alias: make_ref()
    }

    assert {:error, %Error{}} = Snakepit.Value.validate(ticket)

    assert %Outcome{status: :rejected, error: %Error{code: :not_implemented}} =
             Snakepit.await(ticket)

    result = Task.async(fn -> Snakepit.await(ticket) end) |> Task.await()
    assert %Outcome{status: :rejected, error: %Error{code: :not_owner}} = result
  end

  test "a dead scope owner is removed by its monitor", %{red: red} do
    caller = self()

    {owner, ref} =
      spawn_monitor(fn ->
        send(caller, {:opened, Snakepit.open_scope(red)})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:opened, {:ok, scope}}
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, :process, ^owner, :normal}

    wait_for(fn ->
      not Map.has_key?(:sys.get_state(GenServer.whereis(red)).model.scopes, scope.id)
    end)
  end

  test "coordinator loss resets that pool epoch, preserving the peer and rejecting old scope", %{
    red: red,
    blue: blue
  } do
    {:ok, first} = Snakepit.open_scope(red)
    {:ok, other} = Snakepit.open_scope(blue)
    old = GenServer.whereis(red)
    Process.exit(old, :kill)
    wait_for(fn -> (pid = GenServer.whereis(red)) != nil and pid != old end)
    {:ok, fresh} = Snakepit.open_scope(red)
    assert fresh.epoch != first.epoch
    assert {:error, %Error{code: :stale_scope}} = Snakepit.close_scope(red, first)
    assert :ok = Snakepit.close_scope(blue, other)
  end

  defp wait_for(fun, attempts \\ 100)
  defp wait_for(_, 0), do: flunk("expected transition did not occur")

  defp wait_for(fun, attempts) do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(10)
          wait_for(fun, attempts - 1)
        )
  end
end
