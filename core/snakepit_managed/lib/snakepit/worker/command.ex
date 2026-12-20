defmodule Snakepit.Worker.Command do
  @moduledoc false
  alias Snakepit.Core.Error

  # GNU timeout bounds the controller independently of the calling BEAM task.
  # Controller failure never counts as workload reclamation evidence.
  def run(program, arguments, opts \\ []) do
    configured_timeout = Keyword.get(opts, :command_timeout_ms, 10_000)
    output_limit = Keyword.get(opts, :max_output_bytes, 65_536)

    with true <-
           is_integer(configured_timeout) and configured_timeout in 1..120_000 and
             is_integer(output_limit) and output_limit in 1..1_048_576,
         {:ok, timeout_ms} <- remaining_timeout(configured_timeout, opts),
         timeout when is_binary(timeout) <- System.find_executable("timeout"),
         executable when is_binary(executable) <- System.find_executable(program) do
      duration = :erlang.float_to_binary(timeout_ms / 1000, decimals: 3) <> "s"
      wrapper_args = ["--signal=TERM", "--kill-after=1s", duration, executable | arguments]

      port =
        Port.open({:spawn_executable, timeout}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          :use_stdio,
          args: wrapper_args
        ])

      collect(port, [], 0, output_limit, System.monotonic_time(:millisecond) + timeout_ms + 2_000)
    else
      false ->
        {:error, Error.new(:invalid_controller_limits)}

      nil ->
        {:error,
         Error.new(:controller_unavailable, "Required controller executable is unavailable")}

      {:error, _} = error ->
        error
    end
  rescue
    ArgumentError -> {:error, Error.new(:controller_start_failed)}
    ErlangError -> {:error, Error.new(:controller_start_failed)}
  end

  defp remaining_timeout(configured_timeout, opts) do
    remaining =
      case Keyword.get(opts, :controller_deadline_ms) do
        nil ->
          configured_timeout

        deadline when is_integer(deadline) ->
          min(configured_timeout, deadline - System.monotonic_time(:millisecond))

        _ ->
          0
      end

    if remaining > 0, do: {:ok, remaining}, else: {:error, Error.new(:controller_timeout)}
  end

  defp collect(port, chunks, size, limit, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, data}} ->
        if size + byte_size(data) > limit do
          close(port)
          {:error, Error.new(:controller_output_limit)}
        else
          collect(port, [data | chunks], size + byte_size(data), limit, deadline)
        end

      {^port, {:exit_status, status}} ->
        {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary(), status}
    after
      remaining ->
        close(port)
        {:error, Error.new(:controller_timeout)}
    end
  end

  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end
end
