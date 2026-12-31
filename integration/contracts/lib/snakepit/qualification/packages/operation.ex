defmodule Snakepit.Qualification.Packages.Operation do
  @moduledoc """
  Account-local admission for native qualification commands across VM restarts.

  The exclusive directory is an admission exclusion, not cessation evidence.
  A failed or lost original operation leaves it in place. Only that operation's
  successful return and joined resource owners remove it; PID absence, age and
  a different output directory never authorize removal.
  """
  alias Snakepit.Qualification.Packages.{CommandLane, Files}
  @scope "snakepit-native-qualification"
  @maximum_record 16_384

  def run!(operation, work) when is_function(work, 0) do
    with_admission!(admission_root!(), @scope, operation, work, &retired!/0)
  end

  @doc false
  def admission_root! do
    case :os.type() do
      {:unix, :linux} ->
        # /proc/self/status names the running OS account. HOME, XDG paths,
        # cwd and a new output directory are not admission authority.
        status = File.open!("/proc/self/status", [:read, :binary], fn file ->
          case IO.binread(file, 65_537) do
            bytes when is_binary(bytes) and byte_size(bytes) <= 65_536 -> bytes
            _ -> Files.fail("cannot observe the original Linux account identity")
          end
        end)
        authority = File.lstat!("/etc/passwd")
        unless authority.type == :regular and authority.uid == 0 and
            Bitwise.band(authority.mode, 0o022) == 0,
          do: Files.fail("Linux qualification account authority is not protected")
        linux_admission_root!(status, Files.read("/etc/passwd", 1_048_576))
      {:win32, _} ->
        # The approved account has one fixed registry authority. Read it through
        # OTP's OS registry driver, never an uncharged PowerShell/reg.exe child.
        # A missing authority refuses admission; no environment fallback exists.
        {:ok, handle} = :win32reg.open([:read])
        try do
          :ok = :win32reg.change_key(handle,
            ~c"\\hkey_current_user\\Software\\SnakeFoundation\\Qualification")
          {:ok, value} = :win32reg.value(handle, ~c"AdmissionRoot")
          unless is_list(value), do: Files.fail("Windows AdmissionRoot must be an absolute REG_SZ")
          root = List.to_string(value)
          unless Path.type(root) == :absolute and byte_size(root) in 3..4096 and
              not String.contains?(root, ["%", <<0>>, "\r", "\n"]),
            do: Files.fail("Windows AdmissionRoot cannot depend on launcher environment")
          Path.expand(root)
        after
          :ok = :win32reg.close(handle)
        end
      _ -> Files.fail("native qualification requires Linux GNU or Windows MSVC")
    end
  end

  @doc false
  def linux_admission_root!(status, passwd) when byte_size(status) <= 65_536 and byte_size(passwd) <= 1_048_576 do
    uid = case Regex.scan(~r/^Uid:\s+([0-9]+)\s+([0-9]+)\s+([0-9]+)\s+([0-9]+)$/m, status) do
      [[_, uid, uid, uid, uid]] -> uid
      _ -> Files.fail("qualification requires one unambiguous actual Linux account")
    end
    homes = for line <- String.split(passwd, "\n"),
      [_name, _password, ^uid, _gid, _comment, home, _shell] <- [String.split(line, ":")], do: home
    case homes do
      [home] ->
        unless Path.type(home) == :absolute and byte_size(home) in 1..4096 and
            not String.contains?(home, [<<0>>, "\r", "\n"]),
          do: Files.fail("Linux account home must be absolute")
        Path.join([home, ".snake-foundation", "qualification-admission"])
      _ -> Files.fail("exactly one local Linux account home is required for native admission")
    end
  end

  # Explicit roots make the actual filesystem/VM witness isolated. Production
  # entry points use the fixed account scope above, never their fresh output.
  @doc false
  def with_admission!(root, scope, operation, work, retirement)
      when is_function(work, 0) and is_function(retirement, 0) do
    unless Path.type(root) == :absolute and is_binary(scope) and
        Regex.match?(~r/\A[a-z][a-z0-9-]{0,63}\z/, scope) and
        is_binary(operation) and byte_size(operation) in 1..128,
      do: Files.fail("invalid native qualification admission scope")
    root = directory!(root)
    domain = directory!(Path.join(root, scope))
    active = Path.join(domain, "active")
    case File.mkdir(active) do
      :ok -> :ok
      {:error, :eexist} ->
        Files.fail("original native qualification operation still excludes admission: " <> active)
      {:error, reason} ->
        Files.fail("cannot establish native qualification admission: " <> inspect(reason))
    end
    # Failure from this point deliberately retains the exclusion. Even a crash
    # between mkdir and receipt publication must refuse a successor operation.
    :ok = File.chmod(active, 0o700)
    token = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    record = JSON.encode!(%{"schema" => "snake.qualification.admission/1",
      "scope" => scope, "operation" => operation, "original_vm_pid" => System.pid(),
      "admission_root" => root,
      "token" => token, "state" => "original_operation_active",
      "release" => "original successful completion and resource-owner retirement only"}) <> "\n"
    true = byte_size(record) <= @maximum_record
    receipt = Path.join(active, "lease.json")
    File.write!(receipt, record, [:exclusive, :sync])
    :ok = File.chmod(receipt, 0o600)
    value = work.()
    :ok = retirement.()
    # Refuse intervening changes. There is no wildcard cleanup, stale-PID test,
    # timeout eviction, reset entry point or untrusted receipt-based takeover.
    directory!(active)
    unless File.ls!(active) == ["lease.json"] and Files.read(receipt, @maximum_record) == record,
      do: Files.fail("original native qualification admission identity changed")
    File.rm!(receipt)
    File.rmdir!(active)
    value
  end

  defp retired! do
    unless CommandLane.snapshot() == %{capacity: 32, outstanding: 0, fenced: false, obligations: []},
      do: Files.fail("original native command resources remain charged")
    # The exported tool-only package coordinator has no service implementation.
    # When running the full qualification project, the original ServiceCapacity
    # must also have observed every service's native exit/EOF and worker DOWN.
    service = Snakepit.Qualification.ServiceCapacity
    if Code.ensure_loaded?(service) do
      unless service.report() == %{"state" => "clear", "capacity" => 4, "charged" => 0, "records" => []},
        do: Files.fail("original native service resources remain charged")
    end
    :ok
  end

  defp directory!(path) do
    Enum.reduce(Path.split(Path.expand(path)), "", fn part, prefix ->
      current = if prefix == "", do: part, else: Path.join(prefix, part)
      case File.mkdir(current) do
        :ok -> :ok = File.chmod(current, 0o700)
        {:error, :eexist} -> :ok
        {:error, reason} -> Files.fail("native admission directory unavailable: " <> inspect(reason))
      end
      unless File.lstat!(current).type == :directory,
        do: Files.fail("native admission path contains a link or non-directory")
      current
    end)
  end
end
