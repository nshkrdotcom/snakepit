defmodule Snakepit.Qualification.ServiceOwner do
  @moduledoc "Finite physical owner for the independent installed service fixtures."
  alias Snakepit.Qualification.Packages.{Files, PythonImage}
  alias Snakepit.Qualification.ServiceCapacity
  @buffer_limit 65_536
  @total_limit 1_048_576

  defdelegate ensure_capacity!(), to: ServiceCapacity, as: :available!

  def start!(program, arguments, directory, environment, readiness_ms, hard_ms) do
    started = now()
    true = readiness_ms in 1000..10_000 and hard_ms in 1000..120_000
    ending = started + readiness_ms
    ServiceCapacity.available!(ending)

    true =
      is_list(arguments) and length(arguments) <= 128 and
        Enum.all?(
          arguments,
          &(is_binary(&1) and byte_size(&1) <= 8192 and not String.contains?(&1, <<0>>))
        )

    true =
      is_list(environment) and length(environment) <= 128 and
        Enum.all?(environment, fn
          {key, value} when is_binary(key) and (is_binary(value) or is_nil(value)) ->
            byte_size(key) in 1..128 and not String.contains?(key, [<<0>>, "="]) and
              (is_nil(value) or (byte_size(value) <= 8192 and not String.contains?(value, <<0>>)))

          _ ->
            false
        end)

    keys =
      Enum.map(environment, fn {key, _} ->
        if match?({:win32, _}, :os.type()), do: String.downcase(key), else: key
      end)

    true = length(keys) == length(Enum.uniq(keys))
    selected = Files.artifact(program)

    {launcher, environment, image} =
      if match?({:win32, _}, :os.type()) and
           String.downcase(Path.basename(program)) == "python.exe" do
        image = PythonImage.capture!(program)
        {launcher, environment} = PythonImage.launch!(program, image, environment)
        {launcher, environment, image}
      else
        {program, environment, nil}
      end

    lifetime = ending + hard_ms + 30_000
    token = make_ref()
    audit = Path.join(directory, "native-owner")
    File.mkdir!(audit)

    base = %{
      "schema" => "snakepit.foundation.service-owner/1",
      "executable" => selected,
      "native_executable" => Files.artifact(launcher),
      "python_image" => image,
      "argv" => arguments,
      "cwd" => directory,
      "creator_pid" => System.pid(),
      "started_ms" => started,
      "original_readiness_end_ms" => ending,
      "owner_watchdog_end_ms" => lifetime,
      "descendant_cessation" => "not_asserted"
    }

    record!(audit, "intent", Map.put(base, "state", "acquisition_pending"))
    capacity = ServiceCapacity.reserve!(audit, ending)
    caller = self()

    {owner, monitor} =
      spawn_monitor(fn ->
        receive do
          {:activate, ^token} ->
            own(
              caller,
              token,
              launcher,
              arguments,
              directory,
              environment,
              ending,
              lifetime,
              audit,
              base,
              capacity
            )
        after
          max(ending - now(), 0) -> ServiceCapacity.completed(capacity, self(), :not_acquired)
        end
      end)

    handle = %{
      owner: owner,
      monitor: monitor,
      token: token,
      audit: audit,
      deadline: ending,
      lifetime: lifetime,
      started: started,
      capacity: capacity
    }

    try do
      :ok = ServiceCapacity.register!(capacity, owner)
    rescue
      _ -> fail!(handle, "original service capacity registration failed")
    catch
      _, _ -> fail!(handle, "original service capacity registration unresolved")
    end

    send(owner, {:activate, token})

    receive do
      {^token, :acquired, pid} ->
        if now() >= ending, do: fail!(handle, "late original service acquisition")
        Map.put(handle, :pid, pid)

      {^token, :failed, reason} ->
        fail!(handle, "service acquisition failed: #{reason}")

      {:DOWN, ^monitor, :process, ^owner, reason} ->
        fail!(handle, "service owner failed: #{inspect(reason)}")
    after
      max(ending - now(), 0) -> fail!(handle, "original service acquisition end elapsed")
    end
  end

  def read!(handle, count, ending), do: query!(handle, {:read, count}, ending)

  def write!(handle, byte) when byte in ["R", "E"],
    do: query!(handle, {:write, byte}, min(handle.lifetime, now() + 1000))

  # This observes the original I/O owner and absence of an exit receipt. It is
  # never sufficient cessation evidence or an independent OS liveness proof.
  def pending?(handle), do: query!(handle, :pending, min(handle.lifetime, now() + 1000))

  def finish!(%{owner: owner, monitor: monitor} = handle) do
    ending = min(handle.lifetime, now() + 5000)
    :ok = query!(handle, :finish, ending)

    receive do
      {:DOWN, ^monitor, :process, ^owner, :normal} ->
        if now() >= ending, do: fail!(handle, "late external owner DOWN")
        ticket = handle.capacity.ticket

        receive do
          {^ticket, :capacity_retired} ->
            if now() >= ending or not ServiceCapacity.retired?(handle.capacity),
              do: fail!(handle, "original service capacity retirement was late or unresolved")
        after
          max(ending - now(), 0) ->
            fail!(handle, "original capacity owner has not observed retirement")
        end

        record!(handle.audit, "owner-down", %{
          "root_exit_observed" => true,
          "output_complete" => true,
          "owner_down_observed" => true
        })

        :ok

      {:DOWN, ^monitor, :process, ^owner, reason} ->
        fail!(handle, "external owner DOWN failed: #{inspect(reason)}")
    after
      max(ending - now(), 0) -> fail!(handle, "external owner retirement unobserved")
    end
  end

  def cleanup(handle) do
    if not ServiceCapacity.retired?(handle.capacity) do
      ServiceCapacity.unresolved(handle.capacity)
      send(handle.owner, {handle.token, :cancel})
      {:unresolved, handle.audit}
    else
      :retired
    end
  end

  defp query!(handle, operation, ending) do
    ending = min(ending, handle.lifetime)
    if now() >= ending, do: fail!(handle, "original external operation end elapsed")
    reference = make_ref()
    send(handle.owner, {handle.token, :query, self(), reference, operation, ending})

    receive do
      {^reference, {:ok, value}} ->
        if now() >= ending, do: fail!(handle, "late external operation result")
        value

      {^reference, {:error, reason}} ->
        fail!(handle, "external operation refused: #{reason}")

      {token, :failed, reason} when token == handle.token ->
        fail!(handle, "external owner failed: #{reason}")
    after
      max(ending - now(), 0) -> fail!(handle, "original external operation deadline")
    end
  end

  defp own(
         caller,
         token,
         program,
         arguments,
         directory,
         environment,
         ending,
         lifetime,
         audit,
         base,
         capacity
       ) do
    Process.flag(:trap_exit, true)
    caller_monitor = Process.monitor(caller)

    if now() >= ending or not Process.alive?(caller) do
      record!(
        audit,
        "final",
        Map.merge(base, %{"state" => "expired_before_acquisition", "root_exit_observed" => false})
      )

      ServiceCapacity.completed(capacity, self(), :not_acquired)
      send(caller, {token, :failed, "expired_before_acquisition"})
    else
      platform = if match?({:win32, _}, :os.type()), do: [:overlapped_io], else: []

      port =
        Port.open(
          {:spawn_executable, String.to_charlist(program)},
          platform ++
            [
              :binary,
              :exit_status,
              :eof,
              :use_stdio,
              :stderr_to_stdout,
              :hide,
              {:busy_limits_port, {16_384, 65_536}},
              {:busy_limits_msgq, {16_384, 65_536}},
              {:args, Enum.map(arguments, &String.to_charlist/1)},
              {:cd, String.to_charlist(directory)},
              {:env,
               Enum.map(environment, fn {key, value} ->
                 {String.to_charlist(key), if(value, do: String.to_charlist(value), else: false)}
               end)}
            ]
        )

      pid =
        case Port.info(port, :os_pid) do
          {:os_pid, actual} -> actual
          _ -> nil
        end

      state = %{
        port: port,
        caller: caller,
        caller_monitor: caller_monitor,
        token: token,
        capacity: capacity,
        audit: audit,
        lifetime: lifetime,
        buffer: "",
        total: 0,
        exit: nil,
        eof: false,
        pending: nil,
        commands: 0
      }

      Process.put({__MODULE__, :original_state}, state)
      ServiceCapacity.acquired(capacity, self(), pid)

      result =
        try do
          record!(audit, "acquired", Map.merge(base, %{"state" => "acquired", "os_pid" => pid}))
          if is_integer(pid), do: send(caller, {token, :acquired, pid})

          cond do
            not is_integer(pid) -> final(state, "original_process_identity_unobserved")
            now() >= ending -> final(state, "late_acquisition")
            true -> loop(state)
          end
        rescue
          _ -> final(Process.get({__MODULE__, :original_state}), "original_io_owner_exception")
        catch
          _, _ -> final(Process.get({__MODULE__, :original_state}), "original_io_owner_failure")
        end

      # Every normal return above has actual root exit plus EOF. This closes
      # only that already-retired driver, never a still-running native root.
      try do
        Port.close(port)
      rescue
        ArgumentError -> :ok
      end

      identity = identity_unchanged?(base)
      result = Map.put(result, "executable_identity_verified", identity)

      result =
        if not identity and result["state"] == "retired",
          do: Map.put(result, "state", "executable_changed"),
          else: result

      record!(audit, "final", Map.merge(base, Map.put(result, "os_pid", pid)))
      physically_retired = result["root_exit_observed"] and result["output_complete"]

      ServiceCapacity.completed(
        capacity,
        self(),
        if(physically_retired, do: :retired, else: :unresolved)
      )

      if result["state"] == "retired" do
        {reference, ending} = result["completion"]

        if now() < ending,
          do: send(caller, {reference, {:ok, :ok}}),
          else: send(caller, {reference, {:error, "late_original_retirement"}})
      else
        send(caller, {token, :failed, result["state"]})
      end
    end
  rescue
    error ->
      ServiceCapacity.completed(capacity, self(), :unresolved)
      send(caller, {token, :failed, Exception.message(error)})
  end

  defp identity_unchanged?(base) do
    Files.verify_artifact!(base["executable"])
    Files.verify_artifact!(base["native_executable"])

    is_nil(base["python_image"]) or
      PythonImage.verify!(base["executable"]["path"], base["python_image"]) ==
        base["python_image"]
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp loop(state) do
    # Preserve already consumed exit/EOF observations across a later callback or
    # receipt-I/O exception. Reverting to the acquisition snapshot would wait
    # forever for evidence this same original owner has already consumed.
    Process.put({__MODULE__, :original_state}, state)

    case settle(state) do
      {:done, result} ->
        result

      {:continue, state} ->
        wait_end =
          case state.pending do
            {_, _, end_at} -> min(state.lifetime, end_at)
            nil -> state.lifetime
          end

        if now() >= wait_end do
          final(state, "original_deadline")
        else
          port = state.port
          token = state.token
          caller = state.caller
          monitor = state.caller_monitor

          receive do
            {^port, {:data, bytes}}
            when byte_size(state.buffer) + byte_size(bytes) <= @buffer_limit and
                   state.total + byte_size(bytes) <= @total_limit ->
              loop(%{
                state
                | buffer: state.buffer <> bytes,
                  total: state.total + byte_size(bytes)
              })

            {^port, {:exit_status, status}} ->
              loop(%{state | exit: status})

            {^port, :eof} ->
              loop(%{state | eof: true})

            {:EXIT, ^port, :normal} ->
              loop(state)

            {^token, :query, ^caller, reference, operation, end_at} ->
              query(state, reference, operation, min(end_at, state.lifetime))

            {^token, :cancel} ->
              final(state, "cancelled; original resources retained")

            {:DOWN, ^monitor, :process, ^caller, _} ->
              final(state, "caller_down; original resources retained")

            {^port, _} ->
              final(state, "invalid_or_over_limit_output")

            {:EXIT, ^port, _} ->
              final(state, "port_failed")
          after
            max(wait_end - now(), 0) -> final(state, "original_deadline")
          end
        end
    end
  end

  defp query(state, reference, operation, ending) do
    cond do
      now() >= ending or state.commands >= 256 ->
        send(state.caller, {reference, {:error, "original_deadline_or_capacity"}})
        final(state, "original_deadline_or_capacity")

      operation == :pending ->
        send(
          state.caller,
          {reference, {:ok, is_nil(state.exit) and Port.info(state.port) != nil}}
        )

        loop(%{state | commands: state.commands + 1})

      state.pending != nil ->
        send(state.caller, {reference, {:error, "one_original_operation_already_pending"}})
        loop(state)

      match?({:read, count} when is_integer(count) and count in 0..@buffer_limit, operation) ->
        loop(%{state | pending: {reference, operation, ending}, commands: state.commands + 1})

      operation == :finish and state.buffer == "" and is_nil(state.exit) ->
        if Port.command(state.port, "E", [:nosuspend]),
          do:
            loop(%{state | pending: {reference, :finish, ending}, commands: state.commands + 1}),
          else: final(state, "finish_input_busy")

      match?({:write, byte} when byte in ["R", "E"], operation) and is_nil(state.exit) ->
        accepted = Port.command(state.port, elem(operation, 1), [:nosuspend])

        send(
          state.caller,
          {reference, if(accepted, do: {:ok, true}, else: {:error, "input_busy"})}
        )

        if accepted,
          do: loop(%{state | commands: state.commands + 1}),
          else: final(state, "input_busy")

      true ->
        final(state, "invalid_or_premature_original_exit")
    end
  end

  defp settle(%{pending: {reference, {:read, count}, ending}} = state)
       when byte_size(state.buffer) >= count do
    if now() >= ending do
      {:done, final(state, "late_read")}
    else
      <<bytes::binary-size(^count), remaining::binary>> = state.buffer
      send(state.caller, {reference, {:ok, bytes}})
      {:continue, %{state | pending: nil, buffer: remaining}}
    end
  end

  defp settle(%{pending: {reference, :finish, ending}, exit: 0, eof: true, buffer: ""} = state) do
    if now() < ending,
      do: {:done, Map.put(final(state, "retired"), "completion", {reference, ending})},
      else: {:done, final(state, "late_exit")}
  end

  defp settle(%{exit: code, eof: true} = state) when is_integer(code),
    do: {:done, final(state, "unexpected_exit")}

  defp settle(state), do: {:continue, state}

  defp final(state, "retired") do
    Process.put({__MODULE__, :original_state}, state)
    evidence(state, "retired")
  end

  defp final(state, label) do
    Process.put({__MODULE__, :original_state}, state)
    ServiceCapacity.unresolved(state.capacity)

    try do
      record!(state.audit, "failure", evidence(state, label))
    rescue
      _ -> :unrecorded_failure
    end

    send(state.caller, {state.token, :failed, label})
    # The original Port remains the actual process-wait identity after the
    # logical operation ends. Caller loss, close and timeout cannot replace it
    # with a reusable PID. One bounded owner retains it until exit plus EOF.
    await_original_retirement(%{state | buffer: "", pending: nil}, label)
  end

  defp await_original_retirement(%{exit: exit, eof: true} = state, label) when is_integer(exit) do
    Process.put({__MODULE__, :original_state}, state)
    evidence(state, label)
  end

  defp await_original_retirement(state, label) do
    Process.put({__MODULE__, :original_state}, state)
    port = state.port

    receive do
      {^port, {:exit_status, status}} when is_integer(status) ->
        await_original_retirement(%{state | exit: status}, label)

      {^port, :eof} ->
        await_original_retirement(%{state | eof: true}, label)

      {^port, {:data, bytes}} ->
        await_original_retirement(
          %{state | total: min(@total_limit, state.total + byte_size(bytes))},
          label
        )

      {:EXIT, ^port, _} ->
        await_original_retirement(state, label)

      _ ->
        await_original_retirement(state, label)
    end
  end

  defp evidence(state, label),
    do: %{
      "state" => label,
      "root_exit_observed" => is_integer(state.exit),
      "exit" => state.exit,
      "output_complete" => state.eof,
      "output_bytes" => state.total,
      "outstanding_bytes" => byte_size(state.buffer),
      "completed_at_ms" => now()
    }

  defp fail!(handle, reason) do
    cleanup(handle)
    Files.fail(reason <> "; retain original service owner " <> handle.audit)
  end

  defp record!(audit, name, value) do
    value = Map.delete(value, "completion")
    File.write!(Path.join(audit, name <> ".json"), JSON.encode!(value), [:exclusive, :sync])
  end

  defp now, do: System.monotonic_time(:millisecond)
end
