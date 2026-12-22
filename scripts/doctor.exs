# Run with elixir scripts/doctor.exs [tools|ready|live]. Never fetch or build.
defmodule ContractDoctor do
  @root Path.expand("..", __DIR__)
  @consumer Path.join(@root, "integration/contracts")
  def run(args) do
    profile =
      case args do
        [] -> "ready"
        [name] when name in ["tools", "ready", "live"] -> name
        _ -> fail("expected tools, ready or live")
      end

    case :os.type() do
      {:unix, :linux} -> :ok
      {:win32, _} -> :ok
      {:unix, :darwin} -> fail("unsupported_platform: macOS qualification deferred")
      _ -> fail("unsupported platform")
    end

    unless System.version() == "1.20.5" and to_string(:erlang.system_info(:otp_release)) == "29" and
             to_string(System.build_info()[:otp_release]) == "29",
           do: fail("use Elixir 1.20.5 built for OTP 29")

    otp = Path.join([to_string(:code.root_dir()), "releases", "29", "OTP_VERSION"])

    unless File.regular?(otp) and String.trim(File.read!(otp)) == "29.1.2",
      do: fail("expected OTP 29.1.2")

    for tool <- ~w(erl elixir mix), do: executable(tool)
    command("mix", ["help", "hex.info"], @consumer, [{"HEX_OFFLINE", "1"}])
    extras(profile)

    unless profile == "tools" do
      lock = file(Path.join(@consumer, "mix.lock")) |> File.read!()

      for name <- ~w(stream_data) do
        unless String.contains?(lock, ~s("#{name}":)), do: fail("unlocked package #{name}")
        file(Path.join([@consumer, "deps", name, "mix.exs"]))
      end

      command("mix", ["deps.loadpaths", "--no-compile", "--no-listeners"], @consumer, [
        {"MIX_ENV", "test"},
        {"HEX_OFFLINE", "1"}
      ])
    end

    IO.puts("Prerequisites available for #{profile}. No tests run. No production qualification.")
  end

  defp fail(reason) do
    IO.puts(:stderr, "BLOCKED: #{reason}. See guides/contract_development.md")
    System.halt(2)
  end

  defp file(path) do
    unless File.regular?(path) and File.stat!(path).size > 0, do: fail("missing #{path}")
    path
  end

  defp executable(name), do: System.find_executable(name) || fail("missing #{name}")

  defp command(tool, args, cwd, env) do
    path = if Path.type(tool) == :absolute, do: file(tool), else: executable(tool)

    case System.cmd(path, args, cd: cwd, env: env, stderr_to_stdout: true) do
      {output, 0} -> output
      {_, code} -> fail("#{Path.basename(tool)} #{hd(args)} exited #{code}")
    end
  end

  defp extras("live"), do: fail("run the live cross-language gate from SnakeBridge")
  defp extras(_), do: :ok
end

ContractDoctor.run(System.argv())
