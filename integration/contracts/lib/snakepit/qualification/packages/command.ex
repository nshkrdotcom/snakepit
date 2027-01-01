defmodule Snakepit.Qualification.Packages.Command do
  @moduledoc false
  alias Snakepit.Qualification.Packages.Files, as: F
  @max_output 8_388_608

  # ERTS handles Windows batch files. Reject command expansion in their inputs.
  defp check_arguments!(program, args) do
    if match?({:win32, _}, :os.type()) and
         String.downcase(Path.extname(program)) in [".bat", ".cmd"] do
      for argument <- [program | args] do
        if String.contains?(argument, ["\"", "%", "!", "^", "&", "|", "<", ">", "\r", "\n"]),
          do:
            F.fail(
              "Windows command-script argument needs a metacharacter-free path or file input"
            )
      end
    end
  end

  def package!(ctx, program, args, cwd, env \\ nil, timeout \\ 1_800_000),
    do: run!(program, args, cwd, env || ctx.env, ctx.logs, timeout)

  def run!(program, args, cwd, env, logs, timeout \\ 1_800_000) do
    check_arguments!(program, args)
    digest = F.sha(F.read(program))

    environment =
      for {k, v} <- env,
          do: {String.to_charlist(k), if(v, do: String.to_charlist(v), else: false)}

    deadline = System.monotonic_time(:millisecond) + timeout

    port =
      Port.open({:spawn_executable, program}, [
        :binary,
        :use_stdio,
        :exit_status,
        :hide,
        args: args,
        cd: cwd,
        env: environment
      ])

    try do
      output = collect(port, deadline, @max_output, [])
      ^digest = F.sha(F.read(program))

      record = %{
        "schema" => "snake.packages.command/1",
        "program" => program,
        "args" => args,
        "exit" => 0,
        "executable_sha256" => digest,
        "output_bytes" => byte_size(output),
        "output_sha256" => F.sha(output)
      }

      File.mkdir_p!(logs)
      name = Base.encode16(:crypto.strong_rand_bytes(12)) <> ".json"
      File.write!(Path.join(logs, name), JSON.encode!(record), [:exclusive])
      {output, record}
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  defp collect(port, deadline, remaining, acc) do
    left = deadline - System.monotonic_time(:millisecond)
    if left <= 0, do: F.fail("command deadline exceeded")

    receive do
      {^port, {:data, bytes}} when byte_size(bytes) <= remaining ->
        collect(port, deadline, remaining - byte_size(bytes), [bytes | acc])

      {^port, {:data, _}} ->
        F.fail("command output limit exceeded")

      {^port, {:exit_status, 0}} ->
        IO.iodata_to_binary(Enum.reverse(acc))

      {^port, {:exit_status, code}} ->
        F.fail("command exited with #{code}")
    after
      left -> F.fail("command deadline exceeded")
    end
  end
end
