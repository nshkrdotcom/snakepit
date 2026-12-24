defmodule Snakepit.PoolTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Operation, Outcome, Request, Target, Trace}

  defmodule Executor do
    @behaviour Snakepit.Core.Executor
    def invoke(target, request, opts) do
      true = self() == Keyword.fetch!(opts, :caller)
      caller = Keyword.fetch!(opts, :observer)
      send(caller, {:executing, self(), target, request})

      receive do
        :complete -> Outcome.completed(request, request.operation.payload)
      after
        request.budget_ms -> Outcome.unknown(request, :deadline)
      end
    end

    def open_scope(_, "outcome-instead-of-scope", opts) do
      request = %Request{
        request_id: opts[:request_id],
        attempt_id: opts[:attempt_id],
        trace: opts[:trace],
        budget_ms: opts[:budget_ms],
        operation: %Operation{namespace: "snakepit.resource", name: "open_scope", payload: %{}}
      }

      Outcome.completed(request, nil)
    end

    def open_scope(_, _, _) do
      {:ok,
       %Snakepit.Core.Scope{
         authority_id: "foreign",
         authority_epoch: "epoch",
         domain_id: "other",
         domain_epoch: "guest",
         id: "scope",
         owner_id: "impostor"
       }}
    end

    def close_scope(_, _, _), do: raise("not used in this test")
    def release(_, _, _, _), do: raise("not used in this test")
  end

  defp request(id, budget \\ 5_000) do
    %Request{
      request_id: id,
      attempt_id: id <> "-attempt",
      budget_ms: budget,
      trace: %Trace{trace_id: "trace", span_id: "span"},
      operation: %Operation{namespace: "test", name: "echo", payload: id}
    }
  end

  defp start_pool(opts \\ []) do
    workers = [%Target{authority_id: "host", selector: {:worker, "one"}}]

    start_supervised!(
      {Snakepit.Pool,
       Keyword.merge(
         [workers: workers, executor: Executor, executor_options: [observer: self()]],
         opts
       )}
    )
  end

  test "same original owner and trace reach the executor directly" do
    pool = start_pool()
    task = Task.async(fn -> Snakepit.Pool.invoke(pool, request("call")) end)
    assert_receive {:executing, runner, target, observed}
    assert runner == task.pid
    assert target.selector == {:worker, "one"}
    assert observed.trace.trace_id == "trace"
    assert observed.budget_ms <= 5_000
    send(runner, :complete)
    assert %Outcome{status: :completed, value: "call"} = Task.await(task)
    assert %{active: 0, queued: 0} = Snakepit.Pool.status(pool)
  end

  test "queue bound is enforced before any extra execution" do
    pool = start_pool(max_queue: 0)
    first = Task.async(fn -> Snakepit.Pool.invoke(pool, request("first")) end)
    assert_receive {:executing, runner, _, _}

    assert %Outcome{status: :rejected, error: %{code: :queue_full}} =
             Snakepit.Pool.invoke(pool, request("second"))

    refute_receive {:executing, _, _, %{request_id: "second"}}, 0
    send(runner, :complete)
    assert %Outcome{status: :completed} = Task.await(first)
  end

  test "queued owner death removes both logical and physical queue entry" do
    pool = start_pool(max_queue: 1)
    first = Task.async(fn -> Snakepit.Pool.invoke(pool, request("first")) end)
    assert_receive {:executing, runner, _, _}
    queued = spawn(fn -> Snakepit.Pool.invoke(pool, request("queued")) end)
    # A synchronization call after the submit is not a cross-sender ordering guarantee;
    # poll only a bounded observable state, never a sleep assumed to establish readiness.
    await_queue(pool, 1, 100)
    Process.exit(queued, :kill)
    await_queue(pool, 0, 100)
    send(runner, :complete)
    assert %Outcome{status: :completed} = Task.await(first)
  end

  test "mailbox residence consumes the caller budget before dispatch" do
    pool = start_pool(max_queue: 0)
    :ok = :sys.suspend(pool)
    task = Task.async(fn -> Snakepit.Pool.invoke(pool, request("expired", 50)) end)
    await_mailbox(pool, 100)
    assert %Outcome{error: %{code: :queue_full}} = Snakepit.Pool.invoke(pool, request("extra"))
    assert %Outcome{status: :rejected, error: %{code: :deadline}} = Task.await(task)
    :ok = :sys.resume(pool)
    assert %{active: 0, queued: 0} = Snakepit.Pool.status(pool)
    refute_receive {:executing, _, _, %{request_id: "expired"}}, 0
  end

  test "opening a scope validates selected worker and original owner" do
    pool = start_pool()
    assert {:error, %{code: :scope_open_unknown}} = Snakepit.Pool.open_scope(pool, "owner")
  end

  test "an invocation outcome cannot masquerade as a confirmed opened scope" do
    pool = start_pool()

    assert {:error, %{code: :scope_open_unknown}} =
             Snakepit.Pool.open_scope(pool, "outcome-instead-of-scope")
  end

  defp await_mailbox(_, 0), do: flunk("call never reached suspended pool")

  defp await_mailbox(pool, attempts) do
    case Process.info(pool, :message_queue_len) do
      {:message_queue_len, size} when size > 0 ->
        :ok

      _ ->
        receive do
        after
          1 -> await_mailbox(pool, attempts - 1)
        end
    end
  end

  defp await_queue(_, _, 0), do: flunk("queue state did not converge")

  defp await_queue(pool, expected, attempts) do
    case Snakepit.Pool.status(pool) do
      %{queued: ^expected} ->
        :ok

      _ ->
        receive do
        after
          1 -> await_queue(pool, expected, attempts - 1)
        end
    end
  end
end
