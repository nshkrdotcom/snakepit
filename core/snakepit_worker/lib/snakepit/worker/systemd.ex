defmodule Snakepit.Worker.Systemd do
  @moduledoc """
  Optional Linux owned-worker provider for the system manager and unified cgroup v2.

  Requires systemd 254+ (`--expand-environment=no`), GNU timeout/sync/find, a private
  writable record directory, and permission to manage the configured service.
  Intent includes an explicit `:user` and an absolute `:command` argv. It never
  falls back to a PID kill or a bare Port. No Python semantics are included.

  One local custodian owns each intent. This is not a distributed lease service:
  moving lifecycle authority between concurrent host nodes requires fencing that
  this initial composition does not claim. Containment covers the assigned
  cgroup subtree; it is not an adversarial sandbox for code escaping that boundary.
  """
  import Kernel, except: [inspect: 2]
  @behaviour Snakepit.Worker.Lifecycle.Provider
  alias Snakepit.Core.{Contract, Error, Value}
  alias Snakepit.Worker.Command
  alias Snakepit.Worker.Lifecycle.Provider

  @properties ~w(Id LoadState ActiveState SubState Job ControlGroup InvocationID Description Type ExitType KillMode SendSIGKILL Restart MemoryMax TasksMax)
  @record_keys ~w(format identity_algorithm manager_domain launch_proof_ref store_namespace id user command working_directory environment_file unit control_group cgroup_root stop_timeout_ms memory_max_bytes max_tasks)

  @doc "Acquire kernel-held locks for this store and manager namespace in the supervising process."
  def acquire(opts) do
    dir = Keyword.fetch!(opts, :record_dir)

    with :ok <- private_directory(dir),
         {:ok, stat} <- File.stat(dir),
         {:ok, directory} <- lock({:directory, stat.major_device, stat.minor_device, stat.inode}) do
      case lock({:namespace, Keyword.get(opts, :store_namespace, Path.expand(dir))}) do
        {:ok, namespace} ->
          locks = [directory, namespace]

          check = fn ->
            Enum.all?(locks, &match?({:ok, _}, :socket.sockname(&1))) and
              Provider.authority?(opts)
          end

          {:ok, opts |> Keyword.put(:store_locks, locks) |> Keyword.put(:authority_check, check)}

        error ->
          :socket.close(directory)
          error
      end
    else
      _ -> failure(:store_authority_unavailable)
    end
  end

  defp lock(identity) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary(identity))

    with {:ok, socket} <- :socket.open(:local, :dgram, :default) do
      case :socket.bind(socket, %{
             family: :local,
             path: <<0, "snakepit.custody/", digest::binary>>
           }) do
        :ok ->
          {:ok, socket}

        _ ->
          :socket.close(socket)
          failure(:store_authority_unavailable)
      end
    end
  end

  @impl true
  def reconcile(opts) do
    if Keyword.has_key?(opts, :store_locks) do
      reconcile_locked(opts)
    else
      with {:ok, locked} <- acquire(opts) do
        try do
          reconcile_locked(locked)
        after
          Enum.each(locked[:store_locks], &:socket.close/1)
        end
      end
    end
  end

  defp reconcile_locked(opts) do
    directory = Keyword.get(opts, :record_dir)
    maximum = Keyword.get(opts, :max_records, 1_024)
    budget = Keyword.get(opts, :reconcile_timeout_ms, 60_000)

    result =
      if Provider.authority?(opts) and absolute?(directory) and is_integer(maximum) and
           maximum in 1..8_192 and
           is_integer(budget) and budget in 1..3_600_000 do
        bounded_opts =
          opts
          |> Keyword.put(:controller_deadline_ms, System.monotonic_time(:millisecond) + budget)
          |> Keyword.put(:max_output_bytes, min(1_048_576, (maximum + 1) * 128))

        with :ok <- private_directory(directory),
             :ok <- discard_pending_records(directory, maximum, bounded_opts),
             {:ok, names} <- inventory(directory, maximum, bounded_opts),
             :ok <- validate_inventory(directory, names, bounded_opts) do
          Enum.reduce_while(names, :ok, fn name, :ok ->
            result =
              with {:ok, record} <- read_record(Path.join(directory, name)),
                   intent <- intent_from_record(record),
                   recovery_opts <- record_options(record, bounded_opts),
                   {:ok, plan} <- plan(intent, recovery_opts),
                   true <- name == plan.unit <> ".intent" and record == plan.record,
                   {:ok, status} <- inspect(intent, recovery_opts) do
                case status do
                  :absent ->
                    retire_record(intent, recovery_opts)

                  {:present, original} ->
                    case reclaim(intent, original, :cold_start_reconciliation, recovery_opts) do
                      {:ok, :gone} -> retire_record(intent, recovery_opts)
                      {:error, _} = error -> error
                    end
                end
              else
                false -> failure(:intent_conflict)
                {:error, _} = error -> error
              end

            case result do
              :ok -> {:cont, :ok}
              {:error, _} = error -> {:halt, error}
            end
          end)
        end
      else
        failure(:invalid_reconciliation_limits)
      end

    case result do
      :ok -> :ok
      {:error, %Error{}} = error -> error
      {:error, _} -> failure(:reconciliation_io_failed)
    end
  end

  defp validate_inventory(directory, names, opts) do
    Enum.reduce_while(names, :ok, fn name, :ok ->
      with {:ok, record} <- read_record(Path.join(directory, name)),
           {:ok, plan} <- plan(intent_from_record(record), record_options(record, opts)),
           true <- name == plan.unit <> ".intent" and record == plan.record do
        {:cont, :ok}
      else
        _ -> {:halt, failure(:unsupported_or_conflicting_intent)}
      end
    end)
  end

  @impl true
  def inventory(opts) do
    directory = Keyword.get(opts, :record_dir)
    maximum = Keyword.get(opts, :max_records, 1_024)
    budget = Keyword.get(opts, :reconcile_timeout_ms, 60_000)

    if absolute?(directory) and is_integer(maximum) and maximum in 1..8_192 and
         is_integer(budget) and budget in 1..3_600_000 do
      bounded =
        opts
        |> Keyword.put(:controller_deadline_ms, System.monotonic_time(:millisecond) + budget)
        |> Keyword.put(:max_output_bytes, min(1_048_576, (maximum + 1) * 128))

      with {:ok, %File.Stat{type: :directory, mode: mode}} <- File.lstat(directory),
           true <- Bitwise.band(mode, 0o077) == 0,
           {:ok, names} <- inventory(directory, maximum, bounded) do
        Enum.reduce_while(names, {:ok, []}, fn name, {:ok, records} ->
          with {:ok, record} <- read_record(Path.join(directory, name)),
               intent = intent_from_record(record),
               recovery_opts <- record_options(record, bounded),
               {:ok, plan} <- plan(intent, recovery_opts),
               true <- name == plan.unit <> ".intent" and record == plan.record,
               {:ok, status} <- inspect(intent, recovery_opts) do
            {:cont, {:ok, [%{id: record["id"], unit: plan.unit, status: status} | records]}}
          else
            _ -> {:halt, failure(:inventory_unproven)}
          end
        end)
      else
        {:error, :enoent} -> {:ok, []}
        _ -> failure(:inventory_unproven)
      end
    else
      failure(:invalid_reconciliation_limits)
    end
  end

  defp inventory(directory, maximum, opts) do
    args = [directory, "-mindepth", "1", "-maxdepth", "1", "-printf", "%f\\0"]

    with {:ok, output} <- successful("find", args, opts) do
      names = String.split(output, <<0>>, trim: true)

      if length(names) <= maximum * 2 and Enum.count(names, &record_name?/1) <= maximum and
           Enum.all?(names, fn name ->
             String.valid?(name) and
               (record_name?(name) or pending_name?(name) or
                  (String.ends_with?(name, ".command") and
                     String.trim_trailing(name, ".command") in names and
                     record_name?(String.trim_trailing(name, ".command"))))
           end),
         do: {:ok, names |> Enum.filter(&record_name?/1) |> Enum.sort()},
         else: failure(:intent_inventory_limit_or_unknown_entry)
    end
  end

  defp record_name?(name), do: Regex.match?(~r/\Asnakepit-[0-9a-f]{64}\.service\.intent\z/, name)

  defp pending_name?(name),
    do: Regex.match?(~r/\Asnakepit-[0-9a-f]{64}\.service\.intent\.pending-[0-9a-f]{32}\z/, name)

  defp discard_pending_records(directory, maximum, opts) do
    with :ok <- authority(opts),
         {:ok, _} <- inventory(directory, maximum, opts),
         {:ok, names} <- File.ls(directory) do
      result =
        Enum.reduce_while(
          Enum.filter(names, &(pending_name?(&1) or String.ends_with?(&1, ".command"))),
          :ok,
          fn name, :ok ->
            path = Path.join(directory, name)

            with :ok <- authority(opts),
                 {:ok, %File.Stat{type: :regular, mode: mode}} <- File.lstat(path),
                 true <- pending_name?(name) or previous_boot_command?(path),
                 true <- not pending_name?(name) or Bitwise.band(mode, 0o077) == 0,
                 :ok <- File.rm(path) do
              {:cont, :ok}
            else
              _ -> {:halt, failure(:unsafe_pending_record)}
            end
          end
        )

      with :ok <- result, {:ok, _} <- successful("sync", ["-f", directory], opts), do: :ok
    end
  end

  defp read_record(path) do
    with {:ok, %File.Stat{type: :regular, size: size, mode: mode}} when size <= 1_048_576 <-
           File.lstat(path),
         true <- Bitwise.band(mode, 0o077) == 0,
         {:ok, bytes} <- File.read(path) do
      decode_record(bytes)
    else
      _ -> failure(:invalid_intent_record)
    end
  end

  @doc "Decodes a bounded, uncompressed immutable intent record without creating atoms."
  def decode_record(<<131, 80, _::binary>>), do: failure(:compressed_intent_forbidden)

  def decode_record(bytes) when is_binary(bytes) and byte_size(bytes) <= 1_048_576 do
    record = :erlang.binary_to_term(bytes, [:safe])

    if is_map(record) and Enum.sort(Map.keys(record)) == Enum.sort(@record_keys) and
         record["format"] == "snakepit.systemd.intent/1" and
         record["identity_algorithm"] == "etf-sha256/1" and record["manager_domain"] == "system" and
         record["launch_proof_ref"] == "snakepit-launch-proof" and
         Value.validate(record, max_depth: 8, max_items: 1_024, max_bytes: 1_048_576) == :ok,
       do: {:ok, record},
       else: failure(:unsupported_or_invalid_intent_record)
  rescue
    ArgumentError -> failure(:invalid_intent_record)
  end

  def decode_record(_), do: failure(:invalid_intent_record)

  # Use the record's original containment inputs, not current desired defaults.
  # A changed store namespace is a different authority and fails closed.
  defp record_options(record, opts) do
    namespace =
      Keyword.get(opts, :store_namespace, Path.expand(Keyword.fetch!(opts, :record_dir)))

    if namespace == record["store_namespace"],
      do: Keyword.put(opts, :cgroup_root, record["cgroup_root"]),
      else: opts
  end

  defp intent_from_record(record),
    do: %{
      id: record["id"],
      user: record["user"],
      command: record["command"],
      working_directory: record["working_directory"],
      environment_file: record["environment_file"],
      stop_timeout_ms: record["stop_timeout_ms"],
      memory_max_bytes: record["memory_max_bytes"],
      max_tasks: record["max_tasks"]
    }

  @impl true
  def persist_intent(intent, opts) do
    result =
      with :ok <- authority(opts),
           {:ok, plan} <- plan(intent, opts),
           :ok <- private_directory(plan.record_dir),
           :ok <-
             immutable_record(
               plan.record_path,
               :erlang.term_to_binary(plan.record, [:deterministic])
             ),
           {:ok, _output} <- successful("sync", ["-f", plan.record_dir], opts),
           do: :ok

    case result do
      :ok ->
        :ok

      {:error, %Error{}} = error ->
        error

      {:error, _} ->
        failure(:intent_io_failed, "Intent was not durably recorded; launch is forbidden")
    end
  end

  @impl true
  def inspect(intent, opts) do
    with {:ok, plan} <- plan(intent, opts),
         :ok <- command_settled(plan),
         :ok <- verify_record(plan),
         :ok <- unified_hierarchy(plan),
         {:ok, properties} <- show(plan.unit, opts) do
      cond do
        properties["LoadState"] == "not-found" ->
          with :ok <- inactive(properties), :ok <- prove_empty(plan), do: {:ok, :absent}

        properties["ActiveState"] in ["inactive", "failed"] ->
          with :ok <- configured_unit(plan, properties),
               :ok <- inactive(properties),
               :ok <- prove_empty(plan),
               do: {:ok, :absent}

        true ->
          with :ok <- configured_unit(plan, properties) do
            if Contract.id?(properties["InvocationID"]),
              do: {:ok, {:present, receipt(plan, properties)}},
              else: failure(:invalid_invocation_identity)
          end
      end
    end
  end

  @impl true
  def launch(intent, opts) do
    with :ok <- authority(opts),
         {:ok, plan} <- plan(intent, opts),
         :ok <- verify_record(plan),
         :ok <- unified_hierarchy(plan),
         :ok <- prove_empty(plan),
         :ok <- authority(opts),
         :ok <- start_unit(plan, opts),
         {:ok, properties} <- show(plan.unit, opts),
         :ok <- configured_unit(plan, properties) do
      if properties["ActiveState"] == "active" and Contract.id?(properties["InvocationID"]),
        do: {:ok, receipt(plan, properties)},
        else: failure(:launch_not_ready)
    else
      {:error, _} = error -> error
    end
  end

  @impl true
  def reclaim(intent, original, _reason, opts) do
    with :ok <- authority(opts),
         {:ok, plan} <- plan(intent, opts),
         :ok <- command_settled(plan),
         :ok <- verify_record(plan),
         :ok <- unified_hierarchy(plan),
         {:ok, properties} <- show(plan.unit, opts) do
      cond do
        properties["LoadState"] == "not-found" ->
          with :ok <- inactive(properties), :ok <- prove_empty(plan), do: {:ok, :gone}

        properties["ActiveState"] in ["inactive", "failed"] ->
          with :ok <- configured_unit(plan, properties),
               :ok <- inactive(properties),
               :ok <- prove_empty(plan),
               do: {:ok, :gone}

        not matching_incarnation?(original, properties) ->
          failure(:stale_lifecycle_receipt)

        true ->
          with :ok <- configured_unit(plan, properties),
               :ok <- authority(opts),
               {:ok, _output} <-
                 manager_command(
                   plan,
                   "systemctl",
                   ["--system", "--no-ask-password", "stop", plan.unit],
                   opts
                 ),
               {:ok, stopped} <- show(plan.unit, opts),
               :ok <- inactive(stopped),
               :ok <- prove_empty(plan),
               do: {:ok, :gone}
      end
    else
      {:error, _} = error -> error
    end
  end

  defp authority(opts),
    do:
      if(Keyword.has_key?(opts, :store_locks) and Provider.authority?(opts),
        do: :ok,
        else: failure(:store_authority_lost)
      )

  @doc "Builds a deterministic local containment plan without executing it."
  def plan(intent, opts) when is_map(intent) do
    command = Map.get(intent, :command)
    user = Map.get(intent, :user)
    record_dir = Keyword.get(opts, :record_dir)

    store_namespace =
      Keyword.get(
        opts,
        :store_namespace,
        if(is_binary(record_dir), do: Path.expand(record_dir), else: nil)
      )

    cgroup_root = Keyword.get(opts, :cgroup_root, "/sys/fs/cgroup")
    stop_timeout = Map.get(intent, :stop_timeout_ms, Keyword.get(opts, :stop_timeout_ms, 5_000))
    memory_max = Map.get(intent, :memory_max_bytes, Keyword.get(opts, :memory_max_bytes))
    max_tasks = Map.get(intent, :max_tasks, Keyword.get(opts, :max_tasks))

    valid =
      Contract.id?(Map.get(intent, :id)) and Contract.id?(user) and absolute?(record_dir) and
        is_binary(store_namespace) and byte_size(store_namespace) in 1..4096 and
        String.valid?(store_namespace) and
        absolute?(cgroup_root) and is_integer(stop_timeout) and stop_timeout in 1..60_000 and
        valid_command?(command) and
        is_integer(memory_max) and memory_max in 1..9_223_372_036_854_775_807 and
        is_integer(max_tasks) and max_tasks in 1..4_294_967_295

    if valid do
      unit =
        "snakepit-" <>
          digest(:erlang.term_to_binary({store_namespace, intent.id}, [:deterministic])) <>
          ".service"

      control_group = "/system.slice/" <> unit

      record = %{
        "format" => "snakepit.systemd.intent/1",
        "identity_algorithm" => "etf-sha256/1",
        "manager_domain" => "system",
        "launch_proof_ref" => "snakepit-launch-proof",
        "store_namespace" => store_namespace,
        "id" => intent.id,
        "user" => user,
        "command" => command,
        "working_directory" => Map.get(intent, :working_directory),
        "environment_file" => Map.get(intent, :environment_file),
        "unit" => unit,
        "control_group" => control_group,
        "cgroup_root" => cgroup_root,
        "stop_timeout_ms" => stop_timeout,
        "memory_max_bytes" => memory_max,
        "max_tasks" => max_tasks
      }

      description = "Snakepit owned " <> digest(:erlang.term_to_binary(record, [:deterministic]))

      arguments = [
        "--system",
        "--no-ask-password",
        "--unit=" <> unit,
        "--description=" <> description,
        "--service-type=exec",
        "--slice=system.slice",
        "--expand-environment=no",
        "--remain-after-exit",
        "--collect",
        "--uid=" <> user,
        "--property=ExitType=cgroup",
        "--property=KillMode=control-group",
        "--property=SendSIGKILL=yes",
        "--property=Restart=no",
        "--property=Delegate=no",
        "--property=TimeoutStopSec=#{stop_timeout}ms",
        "--property=MemoryMax=#{memory_max}",
        "--property=TasksMax=#{max_tasks}"
      ]

      with {:ok, arguments} <- optional_paths(arguments, intent) do
        {:ok,
         %{
           unit: unit,
           control_group: control_group,
           cgroup_root: cgroup_root,
           record: record,
           description: description,
           record_dir: record_dir,
           record_path: Path.join(record_dir, unit <> ".intent"),
           arguments: arguments ++ ["--" | command]
         }}
      end
    else
      failure(
        :invalid_systemd_intent,
        "Explicit user, absolute command, memory/task limits and private record directory are required"
      )
    end
  end

  def plan(_, _), do: failure(:invalid_systemd_intent)

  defp optional_paths(arguments, intent) do
    Enum.reduce_while(
      [
        {:working_directory, "--working-directory="},
        {:environment_file, "--property=EnvironmentFile="}
      ],
      {:ok, arguments},
      fn {key, option}, {:ok, acc} ->
        case Map.get(intent, key) do
          nil ->
            {:cont, {:ok, acc}}

          path ->
            if absolute?(path) and not String.match?(path, ~r/\s/),
              do: {:cont, {:ok, acc ++ [option <> path]}},
              else: {:halt, failure(:invalid_systemd_path)}
        end
      end
    )
  end

  defp valid_command?([executable | _] = command) do
    absolute?(executable) and length(command) <= 128 and
      Enum.all?(command, fn arg ->
        is_binary(arg) and String.valid?(arg) and not String.contains?(arg, <<0>>) and
          byte_size(arg) <= 65_536
      end) and Enum.reduce(command, 0, &(byte_size(&1) + &2)) <= 262_144
  end

  defp valid_command?(_), do: false

  defp absolute?(value),
    do:
      is_binary(value) and byte_size(value) in 1..4096 and String.valid?(value) and
        Path.type(value) == :absolute and not String.contains?(value, <<0>>)

  defp digest(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  @doc "Parses bounded systemctl output without converting peer strings into atoms."
  def parse_properties(text) when is_binary(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.reduce_while({:ok, %{}}, fn line, {:ok, result} ->
      case String.split(line, "=", parts: 2) do
        [key, value] ->
          if Map.has_key?(result, key),
            do: {:halt, failure(:ambiguous_unit_properties)},
            else: {:cont, {:ok, Map.put(result, key, value)}}

        _ ->
          {:halt, failure(:invalid_unit_properties)}
      end
    end)
  end

  @doc "Tests original invocation identity before any unit stop is requested."
  def matching_incarnation?(receipt, properties) when is_map(receipt) and is_map(properties) do
    Contract.id?(receipt["unit"]) and Contract.id?(receipt["invocation_id"]) and
      Contract.id?(receipt["description"]) and
      receipt["unit"] == properties["Id"] and
      receipt["invocation_id"] == properties["InvocationID"] and
      receipt["description"] == properties["Description"] and
      properties["ControlGroup"] in [receipt["control_group"], ""]
  end

  def matching_incarnation?(_, _), do: false

  @doc "Only the recursive populated=0 cgroup event establishes an empty existing subtree."
  def empty_events?(text) when is_binary(text) do
    matches =
      text
      |> String.split("\n", trim: true)
      |> Enum.filter(&String.starts_with?(&1, "populated "))

    matches == ["populated 0"]
  end

  def empty_events?(_), do: false

  @doc "A stopped unit also needs explicit proof that no manager job can activate it later."
  def quiescent_unit?(properties) when is_map(properties) do
    # systemctl show --all renders D-Bus job ID zero as an explicit empty
    # Job= property. Accept numeric zero as well; a missing key is never proof.
    properties["Job"] in ["", "0"] and
      (properties["LoadState"] == "not-found" or
         properties["ActiveState"] in ["inactive", "failed"])
  end

  def quiescent_unit?(_), do: false

  defp show(unit, opts) do
    args = [
      "--system",
      "--no-ask-password",
      "show",
      "--no-pager",
      "--all",
      "--property=" <> Enum.join(@properties, ","),
      unit
    ]

    with {:ok, output, status} <- Command.run("systemctl", args, opts),
         {:ok, properties} <- parse_properties(output) do
      if status == 0 or properties["LoadState"] == "not-found",
        do: {:ok, properties},
        else: failure(:manager_unavailable)
    end
  end

  defp successful(program, args, opts) do
    case Command.run(program, args, opts) do
      {:ok, output, 0} ->
        {:ok, output}

      {:ok, _output, status} ->
        {:error,
         Error.new(:controller_failed, "Controller did not establish success", %{
           "program" => program,
           "status" => status
         })}

      {:error, _} = error ->
        error
    end
  end

  # An OS command can outlive its caller. Keep explicit uncertainty across
  # authority transfer until the original manager command acknowledges success.
  defp manager_command(plan, program, args, opts) do
    marker = plan.record_path <> ".command"

    with :ok <- authority(opts),
         {:ok, boot} <- File.read("/proc/sys/kernel/random/boot_id"),
         :ok <- File.write(marker, boot, [:exclusive, :sync]),
         {:ok, _} <- successful("sync", ["-f", plan.record_dir], opts),
         :ok <- authority(opts),
         {:ok, output} <- successful(program, args, opts),
         :ok <- File.rm(marker),
         {:ok, _} <- successful("sync", ["-f", plan.record_dir], opts) do
      {:ok, output}
    else
      _ -> failure(:manager_command_unresolved)
    end
  end

  defp previous_boot_command?(path) do
    with {:ok, %{type: :regular, size: 37}} <- File.lstat(path),
         {:ok, previous} <- File.read(path),
         {:ok, current} <- File.read("/proc/sys/kernel/random/boot_id") do
      Regex.match?(~r/\A[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\n\z/, previous) and
        previous != current
    else
      _ -> false
    end
  end

  defp command_settled(plan) do
    case File.lstat(plan.record_path <> ".command") do
      {:error, :enoent} -> :ok
      _ -> failure(:manager_command_unresolved)
    end
  end

  defp start_unit(plan, opts) do
    secret = Keyword.get(opts, :launch_secret)

    with true <- is_binary(secret) and byte_size(secret) == 32,
         {:ok, properties} <- show(plan.unit, opts),
         :ok <- inactive(properties),
         true <- properties["LoadState"] == "not-found" do
      # The manager copies a launch-specific credential into its protected
      # per-unit credential directory. The source is ephemeral tmpfs, not the
      # durable intent record or command line. Never restart an old unit with
      # its previous credential source.
      directory =
        Path.join(
          "/dev/shm",
          "snakepit-proof-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
        )

      case File.mkdir(directory) do
        :ok ->
          path = Path.join(directory, "proof")

          try do
            with :ok <- File.chmod(directory, 0o700),
                 :ok <- File.write(path, secret, [:binary, :exclusive]),
                 :ok <- File.chmod(path, 0o600),
                 {properties, command} <- Enum.split_while(plan.arguments, &(&1 != "--")),
                 {:ok, _} <-
                   manager_command(
                     plan,
                     "systemd-run",
                     properties ++
                       ["--property=LoadCredential=snakepit-launch-proof:" <> path] ++ command,
                     opts
                   ),
                 do: :ok
          after
            File.rm(path)
            File.rmdir(directory)
          end

        _ ->
          failure(:launch_credential_unavailable)
      end
    else
      false -> failure(:fresh_launch_required)
      {:error, _} = error -> error
      _ -> failure(:launch_credential_unavailable)
    end
  end

  defp configured_unit(plan, properties) do
    expected = %{
      "Id" => plan.unit,
      "Description" => plan.description,
      "Type" => "exec",
      "ExitType" => "cgroup",
      "KillMode" => "control-group",
      "SendSIGKILL" => "yes",
      "Restart" => "no",
      "MemoryMax" => Integer.to_string(plan.record["memory_max_bytes"]),
      "TasksMax" => Integer.to_string(plan.record["max_tasks"])
    }

    if properties["LoadState"] == "loaded" and
         Enum.all?(expected, fn {key, value} -> properties[key] == value end) and
         properties["ControlGroup"] in [plan.control_group, ""],
       do: :ok,
       else: failure(:unexpected_unit_configuration)
  end

  defp receipt(plan, properties),
    do: %{
      "unit" => plan.unit,
      "invocation_id" => properties["InvocationID"],
      "description" => plan.description,
      "control_group" => plan.control_group
    }

  defp inactive(properties) do
    if quiescent_unit?(properties), do: :ok, else: failure(:unit_not_quiescent)
  end

  defp unified_hierarchy(plan) do
    with {:ok, mountinfo} <- File.read("/proc/self/mountinfo"),
         true <-
           Enum.any?(String.split(mountinfo, "\n"), fn line ->
             String.contains?(line, " - cgroup2 ") and
               Enum.at(String.split(line), 4) == plan.cgroup_root
           end),
         {:ok, _} <- File.read(Path.join(plan.cgroup_root, "cgroup.controllers")) do
      :ok
    else
      _ -> failure(:unified_cgroup_unavailable)
    end
  end

  defp prove_empty(plan) do
    path = Path.join(plan.cgroup_root, String.trim_leading(plan.control_group, "/"))

    case File.read(Path.join(path, "cgroup.events")) do
      {:ok, events} ->
        if empty_events?(events), do: :ok, else: failure(:workload_still_present)

      {:error, :enoent} ->
        case File.lstat(path) do
          {:error, :enoent} -> :ok
          _ -> failure(:reclamation_unproven)
        end

      _ ->
        failure(:reclamation_unproven)
    end
  end

  defp private_directory(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory, mode: mode}} ->
        if Bitwise.band(mode, 0o077) == 0, do: :ok, else: failure(:unsafe_record_directory)

      {:error, :enoent} ->
        with :ok <- File.mkdir_p(path), :ok <- File.chmod(path, 0o700), do: :ok

      _ ->
        failure(:unsafe_record_directory)
    end
  end

  defp immutable_record(path, bytes) do
    temporary = path <> ".pending-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    case File.open(temporary, [:write, :exclusive, :binary]) do
      {:ok, file} ->
        try do
          result =
            try do
              with :ok <- File.chmod(temporary, 0o600),
                   :ok <- IO.binwrite(file, bytes),
                   :ok <- :file.sync(file),
                   do: :ok
            after
              File.close(file)
            end

          with :ok <- result do
            case File.ln(temporary, path) do
              :ok -> :ok
              {:error, :eexist} -> compare_record(path, bytes)
              _ -> failure(:intent_publish_failed)
            end
          end
        after
          File.rm(temporary)
        end

      _ ->
        failure(:intent_write_failed)
    end
  end

  @impl true
  def retire_record(intent, opts) do
    with :ok <- authority(opts),
         {:ok, plan} <- plan(intent, opts),
         {:ok, :absent} <- inspect(intent, opts),
         :ok <- authority(opts),
         :ok <- File.rm(plan.record_path),
         {:ok, _} <- successful("sync", ["-f", plan.record_dir], opts) do
      :ok
    else
      {:error, %Error{}} = error -> error
      _ -> failure(:intent_retirement_unproven)
    end
  end

  defp compare_record(path, bytes) do
    with {:ok, %File.Stat{type: :regular, size: size, mode: mode}} when size <= 1_048_576 <-
           File.lstat(path),
         true <- Bitwise.band(mode, 0o077) == 0,
         {:ok, ^bytes} <- File.read(path) do
      :ok
    else
      _ ->
        failure(
          :intent_conflict,
          "Existing intent differs or is unreadable; it was not overwritten"
        )
    end
  end

  defp verify_record(plan),
    do: compare_record(plan.record_path, :erlang.term_to_binary(plan.record, [:deterministic]))

  defp failure(code, message \\ ""), do: {:error, Error.new(code, message)}
end
