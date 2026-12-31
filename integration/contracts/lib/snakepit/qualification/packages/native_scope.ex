defmodule Snakepit.Qualification.Packages.NativeScope do
  @moduledoc "One original native command tree, checked before its outer command lane retires."
  alias Snakepit.Qualification.Packages.{Command, CommandLane, Files, PythonImage}
  alias __MODULE__.Ownership
  @limit 8_388_608
  @clock "import os,time;os.write(1,(str(os.getpid())+' '+str(time.monotonic_ns())+'\\n').encode('ascii'))"

  def run!(ctx, program, args, cwd, env \\ nil, timeout_ms \\ 1_800_000) when is_map(ctx) do
    run!(program, args, cwd, env || ctx.env, ctx.logs, ctx.tools["python"],
      Path.join(ctx.fixtures, "native_scope.py"), timeout_ms)
  end

  def run!(program, args, cwd, env, logs, python, helper, timeout_ms \\ 1_800_000, opts \\ []) do
    started = System.monotonic_time(:millisecond)
    true = is_integer(timeout_ms) and timeout_ms in 1..1_800_000
    ending = min(started + timeout_ms, Keyword.get(opts, :deadline, started + timeout_ms))
    :ok = CommandLane.ensure_admission!(ending)
    validate_arguments!(args, env)
    if Enum.any?(System.get_env(), fn {key, _} -> String.downcase(key) == "__pyvenv_launcher__" end),
      do: Files.fail("native scope helper requires an unredirected original Python environment")
    cwd = Files.checked_root!(cwd)
    executable = System.find_executable(program) || Files.fail("selected native tool unavailable")
    selected = pin!(executable)
    # A target venv redirector remains inside the original Job. Only the helper
    # itself uses its actual native Python image; no target launcher environment
    # is injected into this separate process scope.
    image = tool_image!(executable)
    {launcher, launched_args} = Command.launcher(executable, args)
    launched = pin!(launcher)
    selected_python = System.find_executable(python) || Files.fail("selected scope Python unavailable")
    python_pin = pin!(selected_python)
    python_image = PythonImage.capture!(selected_python)
    helper_pin = artifact!(helper, 262_144)
    native_python = Map.take(python_image, ~w(path sha256))
    File.mkdir_p!(logs)
    id = "native-scope-" <> Integer.to_string(System.unique_integer([:positive, :monotonic]))
    path = fn suffix -> Path.join(logs, id <> suffix) end

    # The fixed, non-spawning probe consumes the same original BEAM budget.
    # Time already spent receiving its result is subtracted before translating
    # the remaining budget to Python's native monotonic clock.
    {sample, clock} = Command.run!(native_python["path"], ["-I", "-S", "-B", "-c", @clock],
      cwd, [], logs, timeout_ms, deadline: ending, retirement_check: fn original ->
        true = original["executable_identity_verified"] and
          original["program"] == native_python["path"] and original["launcher"] == native_python["path"]
        true = pin!(native_python["path"]) == native_python
        # A launcher exit is not the clock interpreter's original exit. This
        # fixed non-spawning program identifies itself before the charge can
        # retire; malformed output or a redirector PID retains that charge.
        _ = clock_observation!(Files.read(original["output_path"], 64), original)
        :ok
      end)
    clock_observation = clock_observation!(sample, clock)
    original_native_end = clock_observation["monotonic_ns"] +
      max(ending - System.monotonic_time(:millisecond), 0) * 1_000_000
    input = %{"schema" => "snake.native-scope.command/1", "executable" => launched,
      "python" => native_python, "args" => launched_args, "cwd" => cwd,
      "environment" => Map.new(env), "timeout_ms" => timeout_ms,
      "original_end_monotonic_ns" => original_native_end, "stdout" => path.(".stdout"),
      "stderr" => path.(".stderr"), "receipt" => path.(".result.json")}
    bytes = JSON.encode!(input)
    true = byte_size(bytes) <= 65_536
    File.write!(path.(".input.json"), bytes, [:exclusive, :sync])
    File.chmod!(path.(".input.json"), 0o600)
    input_pin = artifact!(path.(".input.json"), 65_536)

    {_diagnostics, outer} = Command.run!(native_python["path"],
      ["-I", "-S", "-B", helper, input_pin["path"]], cwd, [], logs, timeout_ms,
      deadline: ending, retirement_check: fn outer ->
        # A failed target may physically retire. Missing root/readers/scope
        # evidence cannot release the outer lane, even if this helper exited.
        actual = verify!(input_pin["path"], input_pin["sha256"], outer["os_pid"])
        true = actual.input == input
        true = pin!(executable) == selected and pin!(launcher) == launched
        true = tool_image!(executable) == image and pin!(selected_python) == python_pin
        true = PythonImage.verify!(selected_python, python_image) == python_image
        true = artifact!(helper, 262_144) == helper_pin
        :ok
      end)
    actual = verify!(input_pin["path"], input_pin["sha256"], outer["os_pid"])
    receipt = %{"schema" => "snake.packages.native-scope/1", "program" => executable,
      "executable_sha256" => selected["sha256"], "launcher" => launcher,
      "launcher_sha256" => launched["sha256"], "args" => args, "cwd" => cwd,
      "environment" => redact(env), "native_python_image" => image,
      "python_program" => selected_python, "python_program_sha256" => python_pin["sha256"],
      "python_image" => python_image, "helper" => helper_pin, "input" => input_pin,
      "input_commitment" => Map.put(input, "environment", redact(env)),
      "result" => actual.result, "result_artifact" => actual.result_artifact,
      "ownership" => actual.ownership, "ownership_artifact" => actual.ownership_artifact,
      "clock_command" => clock, "clock_observation" => clock_observation, "helper_command" => outer,
      "original_deadline_ms" => ending, "platform" => platform()}
    :ok = validate_receipt!(receipt)
    unless succeeded?(receipt), do: Files.fail("native command tree completed with a failed logical result")
    File.write!(path.(".joined.json"), JSON.encode!(receipt) <> "\n", [:exclusive, :sync])
    {Files.read(input["stdout"], @limit), receipt}
  end

  @doc "Read actual original nested receipts while the charged outer owner is still live."
  def verify!(input_path, input_sha256, helper_pid) do
    bytes = Files.read(input_path, 65_536)
    true = Files.sha(bytes) == input_sha256
    input = Files.json(bytes)
    result_bytes = Files.read(input["receipt"], 262_144)
    result_artifact = artifact_bytes(input["receipt"], result_bytes)
    result = Files.json(result_bytes)
    ownership_bytes = Files.read(result["ownership"]["path"], 262_144)
    ownership_artifact = artifact_bytes(result["ownership"]["path"], ownership_bytes)
    owned = Files.json(ownership_bytes)
    tools = tools(input)
    images = Map.new(tools, fn {tool, _} -> {tool, tool_image!(tool)} end)
    :ok = Ownership.verify_record!(owned, ownership_artifact["path"], helper_pid, tools, images,
      input["timeout_ms"], 0, input["original_end_monotonic_ns"])
    :ok = verify_records!(input, input_sha256, result, owned, helper_pid, images, native_platform(platform()))
    true = ownership_artifact["sha256"] == result["ownership"]["sha256"]
    for name <- ~w(executable python), do: true = pin!(input[name]["path"]) == input[name]
    if result["state"] == "exited" do
      for channel <- ~w(stdout stderr) do
        actual = artifact!(input[channel], @limit)
        true = route_key!(actual["path"]) == route_key!(result[channel]["path"])
        true = Map.take(actual, ~w(bytes sha256)) == Map.take(result[channel], ~w(bytes sha256))
      end
    end
    %{input: input, result: result, ownership: owned,
      result_artifact: result_artifact, ownership_artifact: ownership_artifact}
  end

  @doc "Pure retained join; it does not reopen or replace an artifact worker's native objects."
  def validate_receipt!(receipt) do
    Files.keys!(receipt, ~w(schema program executable_sha256 launcher launcher_sha256 args cwd environment native_python_image python_program python_program_sha256 python_image helper input input_commitment result result_artifact ownership ownership_artifact clock_command clock_observation helper_command original_deadline_ms platform))
    true = receipt["schema"] == "snake.packages.native-scope/1"
    for key <- ~w(program launcher python_program cwd), do: route!(receipt[key])
    for key <- ~w(executable_sha256 launcher_sha256 python_program_sha256), do: true = Files.digest?(receipt[key])
    for key <- ~w(helper input result_artifact ownership_artifact), do: artifact_shape!(receipt[key])
    true = receipt["helper"]["bytes"] in 1..262_144 and receipt["input"]["bytes"] in 1..65_536
    true = receipt["result_artifact"]["bytes"] in 1..262_144 and receipt["ownership_artifact"]["bytes"] in 1..262_144
    :ok = PythonImage.validate!(receipt["python_image"])
    :ok = PythonImage.validate!(receipt["native_python_image"])
    selected_image!(receipt["program"], receipt["executable_sha256"], receipt["native_python_image"], receipt["platform"])
    selected_image!(receipt["python_program"], receipt["python_program_sha256"], receipt["python_image"], receipt["platform"])
    input = receipt["input_commitment"]
    true = input["environment"] == receipt["environment"]
    true = is_map(input["environment"]) and map_size(input["environment"]) <= 32
    for {key, value} <- input["environment"] do
      true = is_binary(key) and byte_size(key) in 1..128
      true = is_nil(value) or Files.digest?(value)
    end
    true = input["python"] == Map.take(receipt["python_image"], ~w(path sha256))
    true = input["executable"] == %{"path" => receipt["launcher"], "sha256" => receipt["launcher_sha256"]}
    true = input["cwd"] == receipt["cwd"]
    true = is_integer(receipt["original_deadline_ms"])
    # The retained route records the already validated Windows script launcher;
    # no current PATH lookup or invented cmd.exe path is used by this pure join.
    if receipt["launcher"] == receipt["program"] do
      true = input["args"] == receipt["args"] and receipt["launcher_sha256"] == receipt["executable_sha256"]
    else
      true = receipt["platform"] == "windows" and String.downcase(Path.extname(receipt["program"])) in [".cmd", ".bat"]
      true = String.downcase(Path.basename(receipt["launcher"])) == "cmd.exe"
      launched = "\"" <> Enum.map_join([receipt["program"] | receipt["args"]], " ", &("\"" <> &1 <> "\"")) <> "\""
      true = input["args"] == ["/D", "/S", "/C", launched]
    end
    clock = receipt["clock_command"]
    outer = receipt["helper_command"]
    :ok = original_command!(clock)
    :ok = original_command!(outer)
    observation = receipt["clock_observation"]
    Files.keys!(observation, ~w(os_pid monotonic_ns))
    true = is_integer(observation["os_pid"]) and observation["os_pid"] > 0
    true = is_integer(observation["monotonic_ns"]) and observation["monotonic_ns"] in 1..9_223_372_036_854_775_807
    sample = Integer.to_string(observation["os_pid"]) <> " " <> Integer.to_string(observation["monotonic_ns"]) <> "\n"
    true = clock_observation!(sample, clock) == observation
    true = input["original_end_monotonic_ns"] >= observation["monotonic_ns"]
    true = clock["command_id"] != outer["command_id"]
    true = clock["program"] == input["python"]["path"] and clock["args"] == ["-I", "-S", "-B", "-c", @clock]
    true = outer["program"] == input["python"]["path"] and outer["args"] == ["-I", "-S", "-B", receipt["helper"]["path"], receipt["input"]["path"]]
    for command <- [clock, outer] do
      true = command["executable_sha256"] == input["python"]["sha256"]
      true = command["launcher"] == command["program"] and command["launcher_sha256"] == command["executable_sha256"]
      true = command["cwd"] == input["cwd"] and command["environment"] == %{}
      true = command["original_deadline_ms"] == receipt["original_deadline_ms"]
    end
    images = Map.new(tools(input), fn {tool, sha} ->
      {tool, if(tool == receipt["program"], do: receipt["native_python_image"],
        else: %{"path" => tool, "sha256" => sha, "pyvenv_cfg" => nil})}
    end)
    :ok = verify_records!(input, receipt["input"]["sha256"], receipt["result"], receipt["ownership"],
      outer["os_pid"], images, native_platform(receipt["platform"]))
    true = route_key!(receipt["result_artifact"]["path"]) == route_key!(input["receipt"])
    true = Map.take(receipt["ownership_artifact"], ~w(path sha256)) == receipt["result"]["ownership"]
    :ok
  end

  defp clock_observation!(sample, original) do
    [_, pid, nanoseconds] = Regex.run(~r/\A([0-9]{1,19}) ([0-9]{1,19})\n\z/, sample)
    pid = String.to_integer(pid)
    nanoseconds = String.to_integer(nanoseconds)
    true = pid > 0 and pid == original["os_pid"] and nanoseconds in 1..9_223_372_036_854_775_807
    true = byte_size(sample) == original["output_bytes"] and Files.sha(sample) == original["output_sha256"]
    %{"os_pid" => pid, "monotonic_ns" => nanoseconds}
  end

  def succeeded?(%{"result" => result, "ownership" => owned}) do
    result["state"] == "exited" and is_nil(result["failure"]) and owned["logical_success"] == true and
      match?([%{"state" => "exited", "exit_code" => 0, "retired" => true,
        "target" => %{"wait_observed" => true, "exit_code" => 0}}], owned["commands"])
  end

  defp verify_records!(input, input_sha256, result, owned, helper_pid, images, platform) do
    Files.keys!(input, ~w(schema executable python args cwd environment timeout_ms original_end_monotonic_ns stdout stderr receipt))
    true = input["schema"] == "snake.native-scope.command/1" and Files.digest?(input_sha256)
    true = is_integer(helper_pid) and helper_pid > 0
    for name <- ~w(executable python) do
      Files.keys!(input[name], ~w(path sha256))
      route!(input[name]["path"])
      true = Files.digest?(input[name]["sha256"])
    end
    true = is_list(input["args"]) and length(input["args"]) <= 255
    true = Enum.all?(input["args"], &(is_binary(&1) and byte_size(&1) <= 32_768 and not String.contains?(&1, <<0>>)))
    for key <- ~w(cwd stdout stderr receipt), do: route!(input[key])
    true = length(Enum.uniq(Enum.map(~w(stdout stderr receipt), &input[&1]))) == 3
    true = is_integer(input["timeout_ms"]) and input["timeout_ms"] in 1..1_800_000
    true = is_integer(input["original_end_monotonic_ns"]) and input["original_end_monotonic_ns"] in 1..9_223_372_036_854_775_807
    Files.keys!(result, ~w(schema state failure input_sha256 owner_pid python original_timeout_ms original_end_monotonic_ns ownership stdout stderr))
    true = result["schema"] == "snake.native-scope.result/1" and result["input_sha256"] == input_sha256
    true = result["owner_pid"] == helper_pid and result["python"] == input["python"]
    true = result["original_timeout_ms"] == input["timeout_ms"] and result["original_end_monotonic_ns"] == input["original_end_monotonic_ns"]
    Files.keys!(result["ownership"], ~w(path sha256))
    true = route_key!(result["ownership"]["path"]) == route_key!(input["receipt"] <> ".ownership.json") and Files.digest?(result["ownership"]["sha256"])
    :ok = Ownership.validate!(owned, helper_pid, tools(input), images, input["timeout_ms"], 0,
      input["original_end_monotonic_ns"], platform)
    true = length(owned["commands"]) in 0..1
    for command <- owned["commands"] do
      true = command["ordinal"] == 0 and route_key!(command["executable"]) == route_key!(input["executable"]["path"])
      true = command["executable_sha256"] == input["executable"]["sha256"]
      true = command["argv_sha256"] == argv_sha256([input["executable"]["path"] | input["args"]])
    end
    case result["state"] do
      "exited" ->
        true = is_nil(result["failure"])
        [command] = owned["commands"]
        true = command["state"] == "exited"
        for channel <- ~w(stdout stderr) do
          artifact_shape!(result[channel])
          pin = result[channel]
          true = route_key!(pin["path"]) == route_key!(input[channel]) and pin["bytes"] in 0..@limit
          true = command[channel]["retained_bytes"] == pin["bytes"] and command[channel]["observed_bytes"] == pin["bytes"]
          true = command[channel]["sha256"] == pin["sha256"] and command[channel]["output_limit"] == false
        end
      "failed" ->
        true = is_binary(result["failure"]) and byte_size(result["failure"]) in 1..128
        true = is_nil(result["stdout"]) and is_nil(result["stderr"]) and owned["logical_success"] == false
    end
    :ok
  end

  @doc false
  def tool_image!(path) do
    if match?({:win32, _}, :os.type()) and String.downcase(Path.basename(path)) in ["python.exe", "pythonw.exe"] do
      PythonImage.capture!(path)
    else
      Map.put(pin!(path), "pyvenv_cfg", nil)
    end
  end
  defp tools(input), do: Map.new(~w(python executable), fn name -> {input[name]["path"], input[name]["sha256"]} end)
  defp selected_image!(program, hash, image, platform) do
    if is_nil(image["pyvenv_cfg"]) do
      true = route_key!(image["path"]) == route_key!(program) and image["sha256"] == hash
    else
      program = route_key!(program)
      true = platform == "windows" and String.downcase(Path.basename(program)) in ["python.exe", "pythonw.exe"]
      true = String.downcase(Path.basename(Path.dirname(program))) == "scripts"
      true = route_key!(image["pyvenv_cfg"]["path"]) == Path.join(Path.dirname(Path.dirname(program)), "pyvenv.cfg")
    end
    :ok
  end
  defp original_command!(command) do
    true = is_map(command) and command["state"] == "exited" and command["exit"] == 0
    true = command["root_exit_observed"] == true and command["output_complete"] == true
    true = command["owner_down_observed"] == true and command["native_retirement_verified"] == true and command["executable_identity_verified"] == true
    true = is_integer(command["os_pid"]) and command["os_pid"] > 0
    true = is_integer(command["output_bytes"]) and command["output_bytes"] in 0..@limit
    true = Files.digest?(command["output_sha256"])
    true = is_binary(command["command_id"]) and byte_size(command["command_id"]) in 1..128
    :ok
  end
  defp validate_arguments!(args, env) do
    true = is_list(args) and length(args) <= 128 and
      Enum.all?(args, &(is_binary(&1) and byte_size(&1) <= 8192 and not String.contains?(&1, <<0>>)))
    true = is_list(env) and length(env) <= 32 and Enum.all?(env, fn
      {key, value} when is_binary(key) and (is_binary(value) or is_nil(value)) ->
        byte_size(key) in 1..128 and not String.contains?(key, [<<0>>, "="]) and String.downcase(key) != "__pyvenv_launcher__" and
          (is_nil(value) or (byte_size(value) <= 8192 and not String.contains?(value, <<0>>)))
      _ -> false
    end)
    keys = Enum.map(env, fn {key, _} -> if(match?({:win32, _}, :os.type()), do: String.downcase(key), else: key) end)
    true = length(keys) == length(Enum.uniq(keys))
    :ok
  end
  defp redact(env), do: Map.new(env, fn {key, value} -> {key, if(is_nil(value), do: nil, else: Files.sha(value))} end)
  defp pin!(path) do
    route!(path)
    Enum.reduce(Path.split(Path.expand(path)), "", fn part, parent ->
      current = if parent == "", do: part, else: Path.join(parent, part)
      true = File.lstat!(current).type != :symlink
      current
    end)
    bytes = Files.read(path, 536_870_912)
    true = byte_size(bytes) > 0
    %{"path" => path, "sha256" => Files.sha(bytes)}
  end
  defp artifact!(path, maximum) do
    route!(path)
    bytes = Files.read(path, maximum)
    artifact_bytes(path, bytes)
  end
  defp artifact_bytes(path, bytes), do: %{"path" => path, "bytes" => byte_size(bytes), "sha256" => Files.sha(bytes)}
  defp artifact_shape!(pin) do
    Files.keys!(pin, ~w(path bytes sha256))
    route!(pin["path"])
    true = is_integer(pin["bytes"]) and pin["bytes"] >= 0 and Files.digest?(pin["sha256"])
    :ok
  end
  defp route!(path) do
    true = is_binary(path) and byte_size(path) in 1..4096 and
      (String.starts_with?(path, "/") or Regex.match?(~r/\A[A-Za-z]:[\\\/]/, path))
    :ok
  end
  @doc false
  def route_key!(path) do
    :ok = route!(path)
    if Regex.match?(~r/\A[A-Za-z]:[\\\/]/, path), do: String.replace(path, "\\", "/"), else: path
  end
  defp platform do
    case :os.type() do
      {:unix, :linux} -> "linux"
      {:win32, _} -> "windows"
    end
  end
  defp native_platform("linux"), do: {:unix, :linux}
  defp native_platform("windows"), do: {:win32, :nt}

  @doc false
  def argv_sha256(argv) do
    # Python's exact json.dumps(argv, separators=(",", ":")) formula escapes
    # DEL and all non-ASCII codepoints, including surrogate pairs for astral text.
    argv |> JSON.encode!() |> String.to_charlist() |> Enum.map(fn
      code when code < 0x7F -> <<code>>
      code when code <= 0xFFFF -> escape(code)
      code -> [escape(0xD800 + Bitwise.bsr(code - 0x10000, 10)), escape(0xDC00 + Bitwise.band(code - 0x10000, 0x3FF))]
    end) |> IO.iodata_to_binary() |> Files.sha()
  end
  defp escape(code), do: "\\u" <> (code |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0"))
end
