defmodule Snakepit.Qualification.Packages.NativeScope.Ownership do
  @moduledoc false
  alias Snakepit.Qualification.Packages.Files

  # This runs inside the original charged outer worker. The interpreter's own
  # exit is insufficient: its exact native child, both reader joins and native
  # scope observations must be present before the outer lane can retire.
  def verify!(path, owner_pid, tools, images, timeout, minimum, ending \\ nil) do
    %{type: :regular, size: size} = File.lstat!(path)
    true = size in 1..262_144 and is_integer(owner_pid) and owner_pid > 0
    bytes = File.open!(path, [:read, :binary], fn io -> IO.binread(io, 262_145) end)
    true = is_binary(bytes) and byte_size(bytes) == size
    {record, _, ""} = :json.decode(bytes, nil, %{null: nil, object_start: fn _ -> %{} end,
      object_push: fn key, value, acc -> false = Map.has_key?(acc, key); Map.put(acc, key, value) end,
      object_finish: fn object, acc -> {object, acc} end})
    verify_record!(record, path, owner_pid, tools, images, timeout, minimum, ending)
  end

  def verify_record!(record, path, owner_pid, tools, images, timeout, minimum, ending) do
    :ok = validate!(record, owner_pid, tools, images, timeout, minimum, ending, :os.type())
    for {launcher, image} <- images do
      true = Snakepit.Qualification.Packages.NativeScope.tool_image!(launcher) == image
    end
    for command <- record["commands"] do
      target_receipts!(path, command)
    end
    :ok
  end

  # Retained worker results can be checked after transfer without reopening
  # that worker's executables or inventing local equivalents. Actual file and
  # image checks are performed by verify!/7 inside the original charged owner.
  def validate!(record, owner_pid, tools, images, timeout, minimum, ending, platform) do
    exact!(record, ~w(schema owner_pid capacity original_timeout_ms original_end_monotonic_ns logical_success state tools images bootstrap commands))
    true = record["schema"] == "snakebridge.observer.python-owner/1" and record["owner_pid"] == owner_pid
    true = record["capacity"] == 1 and record["original_timeout_ms"] == timeout
    true = is_integer(record["original_end_monotonic_ns"]) and record["original_end_monotonic_ns"] > 0
    if ending, do: true = record["original_end_monotonic_ns"] == ending
    true = is_boolean(record["logical_success"]) and record["state"] == "retired"
    expected = Map.new(tools, fn {path, sha} -> {route!(path), sha} end)
    observed_tools = Map.new(record["tools"], fn {path, sha} -> {route!(path), sha} end)
    true = map_size(observed_tools) == map_size(record["tools"]) and observed_tools == expected
    expected_images = Map.new(images, fn {path, image} -> {route!(path), image!(image)} end)
    observed_images = Map.new(record["images"], fn {path, image} -> {route!(path), image!(image)} end)
    true = map_size(observed_images) == map_size(record["images"]) and observed_images == expected_images
    for {launcher, image} <- images do
      :ok = Snakepit.Qualification.Packages.PythonImage.validate!(image)
      _ = route!(launcher)
    end
    exact!(record["bootstrap"], ~w(path sha256))
    _ = route!(record["bootstrap"]["path"])
    true = Enum.any?(Map.values(images), fn image ->
      route!(image["path"]) == route!(record["bootstrap"]["path"]) and
        image["sha256"] == record["bootstrap"]["sha256"]
    end)
    commands = record["commands"]
    true = is_list(commands) and length(commands) in minimum..128
    for {command, index} <- Enum.with_index(commands) do
      exact!(command, ~w(ordinal executable executable_sha256 argv_sha256 os_pid state root_exit_observed exit_code stdout stderr scope target retired))
      true = command["ordinal"] == index and command["retired"] == true
      true = Map.fetch!(expected, route!(command["executable"])) == command["executable_sha256"]
      digest!(command["argv_sha256"])
      if command["state"] == "not_acquired" do
        true = is_nil(command["os_pid"]) and command["root_exit_observed"] == false
        true = is_nil(command["exit_code"]) and is_nil(command["stdout"]) and is_nil(command["stderr"])
        true = is_nil(command["target"])
        if scope = command["scope"] do
          true = match?({:win32, _}, platform)
          exact!(scope, ~w(kind active_processes total_processes terminated_processes assigned original_scope_observed))
          true = scope["kind"] == "windows_job" and scope["active_processes"] == 0 and
            scope["total_processes"] == 0 and scope["terminated_processes"] == 0 and
            scope["assigned"] == false and scope["original_scope_observed"] == true
        end
      else
        true = command["state"] in ~w(exited deadline acquisition_or_io_failed output_limit executable_changed)
        true = is_integer(command["os_pid"]) and command["os_pid"] > 0
        true = command["root_exit_observed"] == true and is_integer(command["exit_code"])
        case command["target"] do
          nil -> true = command["state"] != "exited"
          target ->
            exact!(target, ~w(os_pid acquisition_sha256 wait_sha256 wait_observed exit_code))
            true = is_integer(target["os_pid"]) and target["os_pid"] > 0
            true = target["os_pid"] != command["os_pid"] and target["os_pid"] != owner_pid
            digest!(target["acquisition_sha256"])
            case target["wait_observed"] do
              true ->
                digest!(target["wait_sha256"])
                true = is_integer(target["exit_code"])
                if command["state"] == "exited" do
                  true = command["exit_code"] == if(target["exit_code"] >= 0, do: target["exit_code"], else: 126)
                end
              false ->
                true = is_nil(target["wait_sha256"]) and is_nil(target["exit_code"])
                true = command["state"] != "exited" and record["logical_success"] == false
            end
        end
        for name <- ~w(stdout stderr) do
          channel = command[name]
          exact!(channel, ~w(eof reader_joined limit retained_bytes observed_bytes output_limit sha256))
          true = channel["eof"] == true and channel["reader_joined"] == true
          true = is_integer(channel["limit"]) and channel["limit"] in 1..8_388_608
          true = is_integer(channel["retained_bytes"]) and channel["retained_bytes"] in 0..channel["limit"]
          true = is_integer(channel["observed_bytes"]) and channel["observed_bytes"] >= channel["retained_bytes"]
          true = channel["output_limit"] == (channel["observed_bytes"] > channel["limit"])
          digest!(channel["sha256"])
        end
        scope = command["scope"]
        case scope["kind"] do
          "linux_subreaper" ->
            true = match?({:unix, :linux}, platform)
            exact!(scope, ~w(kind no_remaining_children adopted_waits adopted_waits_sha256 original_scope_observed))
            true = scope["no_remaining_children"] == true and scope["original_scope_observed"] == true
            true = is_integer(scope["adopted_waits"]) and scope["adopted_waits"] >= 0
            digest!(scope["adopted_waits_sha256"])
          "windows_job" ->
            true = match?({:win32, _}, platform)
            exact!(scope, ~w(kind active_processes total_processes terminated_processes assigned original_scope_observed))
            true = scope["active_processes"] == 0 and scope["original_scope_observed"] == true
            true = is_integer(scope["total_processes"]) and scope["total_processes"] >= 0
            true = is_integer(scope["terminated_processes"]) and scope["terminated_processes"] in 0..scope["total_processes"]
            case scope["assigned"] do
              true -> true = scope["total_processes"] >= 1
              false ->
                true = scope["total_processes"] == 0 and scope["terminated_processes"] == 0
                true = command["state"] == "acquisition_or_io_failed" and record["logical_success"] == false
            end
        end
      end
    end
    :ok
  end

  defp target_receipts!(path, command) do
    base = path <> ".target-" <> Integer.to_string(command["ordinal"])
    acquired_path = base <> ".acquired.json"
    waited_path = base <> ".waited.json"
    case command["target"] do
      nil ->
        true = File.lstat(acquired_path) == {:error, :enoent}
        true = File.lstat(waited_path) == {:error, :enoent}
      target ->
        bytes = Files.read(acquired_path, 4096)
        true = Files.sha(bytes) == target["acquisition_sha256"]
        acquired = Files.json(bytes)
        exact!(acquired, ~w(schema owner_pid os_pid argv_sha256))
        true = acquired["schema"] == "snake.native-target.acquired/1"
        true = acquired["owner_pid"] == command["os_pid"] and acquired["os_pid"] == target["os_pid"]
        true = acquired["argv_sha256"] == command["argv_sha256"]
        if target["wait_observed"] do
          bytes = Files.read(waited_path, 4096)
          true = Files.sha(bytes) == target["wait_sha256"]
          waited = Files.json(bytes)
          exact!(waited, ~w(schema owner_pid os_pid acquisition_sha256 exit_code))
          true = waited["schema"] == "snake.native-target.waited/1"
          true = waited["owner_pid"] == command["os_pid"] and waited["os_pid"] == target["os_pid"]
          true = waited["acquisition_sha256"] == target["acquisition_sha256"] and waited["exit_code"] == target["exit_code"]
        else
          true = File.lstat(waited_path) == {:error, :enoent}
        end
    end
    :ok
  end

  defp route!(path) do
    Snakepit.Qualification.Packages.NativeScope.route_key!(path)
  end
  defp image!(image) do
    :ok = Snakepit.Qualification.Packages.PythonImage.validate!(image)
    image = Map.update!(image, "path", &route!/1)
    if image["pyvenv_cfg"],
      do: Map.update!(image, "pyvenv_cfg", &Map.update!(&1, "path", fn path -> route!(path) end)),
      else: image
  end
  defp digest!(value), do: true = is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)
  defp exact!(value, fields), do: true = is_map(value) and Enum.sort(Map.keys(value)) == Enum.sort(fields)
end
