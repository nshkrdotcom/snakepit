defmodule Snakepit.Sub.LinkedTest do
  use ExUnit.Case, async: true

  alias Snakepit.Sub.Binding

  defp deadline, do: System.monotonic_time(:millisecond) + 5000

  defp launch(exe) do
    Sub.spawn_async(exe, [],
      owner: self(),
      owner_death: :terminate,
      containment: :group,
      stdin: :pipe,
      stdout: :capture,
      stderr: :capture,
      output: %{bytes: 262_144, overflow: :block},
      deadline: deadline()
    )
  end

  test "failed startup never supplies a binding" do
    assert {:ok, start} = launch(Path.expand("missing-#{System.unique_integer([:positive])}"))
    assert_receive {:sub_reply, ^start, {:error, _}}, 5500
  end

  test "only the stale binding retires pending work after session loss" do
    assert {:ok, start} = launch("/usr/bin/wc")
    assert_receive {:sub_reply, ^start, {:ok, handle}}, 5500
    # Identify the monitored process only for fault injection.
    {:monitors, before_bind} = Process.info(self(), :monitors)
    assert {:ok, binding} = Binding.bind(handle)
    {:monitors, after_bind} = Process.info(self(), :monitors)
    assert [{:process, session}] = after_bind -- before_bind

    demand = {:read, :stdout, 0, 16}
    assert {:ok, pending} = Binding.submit(binding, demand, deadline())
    assert {:error, :busy} = Binding.submit(pending, demand, deadline())
    {other, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^other, _}, 1000
    assert {:ok, checking} = Binding.submit(pending, :status, deadline())
    assert_receive {:sub_reply, _, _} = message, 5000

    assert {:ok, :status, {:ok, %{containment_actual: :group}}, ^pending} =
             Binding.receive_reply(checking, message)

    Process.exit(session, :kill)
    assert_receive {:DOWN, _, :process, ^session, :killed}, 5000
    assert {:lost, %{stdout: ^demand}, retired} = Binding.submit(pending, :status, deadline())
    assert :unmatched = Binding.receive_reply(retired, message)
    assert {:error, :unavailable} = Binding.submit(retired, :status, deadline())
  end

  defp command(state, op) do
    assert {:ok, next} = Binding.submit(state, op, deadline())
    assert_receive {:sub_reply, _, _} = message, 5000
    assert {:ok, _, result, ^state} = Binding.receive_reply(next, message)
    result
  end

  test "asynchronous byte transfer, event credit and final group cleanup" do
    assert {:ok, start} = launch("/usr/bin/wc")
    assert_receive {:sub_reply, ^start, {:ok, handle}}, 5500
    assert {:ok, state} = Binding.bind(handle)
    assert {:ok, ref} = command(state, :monitor)
    assert_receive {:sub, ^ref, _, seq, _}, 5000
    assert :ok = command(state, {:ack_monitor, ref, seq})
    assert :ok = command(state, {:demonitor, ref})
    id = :crypto.strong_rand_bytes(16)

    assert {:ok, %{op_id: ^id, accepted_bytes: 4}} =
             command(state, {:write, "a b\n", [op_id: id, expected_offset: 0]})

    assert {:ok, %{state: :written, written_bytes: 4}} = command(state, {:await_write, id})
    assert {:ok, _} = command(state, :close_stdin)
    data = drain(state, :stdout, 0, "")
    assert String.split(data) == ["1", "2", "4"]
    assert "" == drain(state, :stderr, 0, "")
    assert {:ok, {:code, 0}} = command(state, {:wait, :root})
    assert {:ok, %{cleanup: {:confirmed, :group}}} = command(state, {:wait, :final})
    assert :ok = command(state, :forget)
  end

  defp drain(state, channel, offset, acc) do
    assert {:ok, %{cursor: ^offset, next_cursor: next, data: data, gap: nil, eof?: eof}} =
             command(state, {:read, channel, offset, 128})

    assert next == offset + byte_size(data)
    if next > offset, do: assert(:ok == command(state, {:ack, channel, next}))
    if eof, do: acc <> data, else: drain(state, channel, next, acc <> data)
  end
end
