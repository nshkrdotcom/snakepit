defmodule Snakepit.FlowTest do
  use ExUnit.Case, async: true
  alias Snakepit.Contract.{Credit, Error, Route, StreamEvent}
  alias Snakepit.StreamWindow

  test "frame and byte credits both bind; no replay or data after terminal" do
    route = %Route{authority: "host", pool: "cpu", epoch: "e", slot: "1", generation: "g"}
    w = StreamWindow.new(route, "a", 2, 30)
    grant = %Credit{route: route, attempt: "a", through_sequence: 0, frames: 2, bytes: 10}
    assert {:ok, w} = StreamWindow.grant(w, grant)
    assert {:ok, ^w} = StreamWindow.grant(w, grant)
    event = %StreamEvent{route: route, attempt: "a", sequence: 1, kind: :data, payload: "a"}
    assert {:error, %Error{code: :credit_limit}} = StreamWindow.accept(w, event, 11)
    assert {:ok, w} = StreamWindow.accept(w, event, 10)
    assert {:error, %Error{code: :sequence}} = StreamWindow.accept(w, event, 10)
    assert {:ok, ^w} = StreamWindow.grant(w, grant)

    assert {:error, %Error{code: :credit_limit}} =
             StreamWindow.accept(w, %{event | sequence: 2}, 1)

    assert {:ok, w} = StreamWindow.grant(w, %{grant | through_sequence: 1})
    assert {:ok, w} = StreamWindow.accept(w, %{event | sequence: 2}, 1)
    terminal = %{event | kind: :end, sequence: 2, payload: nil}
    assert {:ok, w} = StreamWindow.accept(w, terminal, 0)
    assert {:error, %Error{code: :stream_closed}} = StreamWindow.accept(w, terminal, 0)
  end

  test "stale stream attempt cannot consume credit, data bytes come from binding" do
    route = %Route{authority: "host", pool: "cpu", epoch: "e", slot: "1", generation: "g"}
    w = StreamWindow.new(route, "old", 1, 20)
    grant = %Credit{route: route, attempt: "new", through_sequence: 0, frames: 1, bytes: 2}
    assert {:error, %Error{code: :stale_attempt}} = StreamWindow.grant(w, grant)
    event = %StreamEvent{route: route, attempt: "old", sequence: 1, kind: :data, payload: nil}
    assert {:error, %Error{code: :credit_limit}} = StreamWindow.accept(w, event, 0)
  end

  test "stream data and terminal carrying a handle from another scope both fail" do
    route = %Route{authority: "host", pool: "cpu", epoch: "e", slot: "1", generation: "g"}
    scope = %Snakepit.Contract.Scope{id: "s", authority: "host", pool: "cpu", epoch: "e"}
    ref = %Snakepit.Contract.Handle{route: route, scope_id: "other", id: "h", kind: "object"}
    w = StreamWindow.new(route, "a", 1, 30, scope)

    {:ok, w} =
      StreamWindow.grant(w, %Credit{
        route: route,
        attempt: "a",
        through_sequence: 0,
        frames: 1,
        bytes: 30
      })

    event = %StreamEvent{route: route, attempt: "a", sequence: 1, kind: :data, payload: [ref]}
    assert {:error, %Error{code: :stale_handle}} = StreamWindow.accept(w, event, 20)

    assert {:error, %Error{code: :stale_handle}} =
             StreamWindow.accept(w, %{event | kind: :end, sequence: 0}, 0)
  end

  test "transferred scope cannot execute under another owner" do
    registry = __MODULE__.Names
    start_supervised!({Snakepit.Runtime, registry: registry, authority: "host"})
    server = Snakepit.Runtime.pool(registry, "default")
    {:ok, scope} = Snakepit.open_scope(server)

    future =
      Task.async(fn ->
        Snakepit.submit(server, %Snakepit.Contract.Request{
          id: "other",
          scope: scope,
          deadline_ms: Snakepit.monotonic_ms() + 500,
          operation: %Snakepit.Contract.Operation{
            dialect: "test",
            version: 1,
            opcode: "ping",
            payload: nil
          }
        })
      end)

    assert %Snakepit.Contract.Outcome{status: :rejected, error: %Error{code: :not_owner}} =
             Task.await(future)
  end
end
