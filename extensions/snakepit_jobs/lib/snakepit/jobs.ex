defmodule Snakepit.Jobs do
  @moduledoc """
  Single-host, copied-value jobs. Each private directory is one serial worker's
  durable queue and authorization boundary. The returned store contains no live
  connection and can be reopened by any trusted process after a restart.
  """
  alias Exqlite.Sqlite3, as: DB
  alias Snakepit.Core.{Contract, Handle, Operation, Value}

  @enforce_keys [:directory]
  # Single application store. Never accept tenant identity as a submit option.
  # Multi-principal submission must partition keys and reattest on dispatch.
  defstruct [
    :directory,
    principal: %Snakepit.Core.Principal{kind: :local_host, subject: "application"}
  ]

  def submit_intent(_, %Snakepit.Core.ExecutionProfile.DurableIntent{}),
    do: Snakepit.Core.Error.deferred("principal_bound_durable_admission")

  # The versioned table is also the worker protocol. Commit each transition before
  # acknowledging acceptance, invoking foreign code, or making a result visible.
  @application_id 0x534A4F42
  @schema """
  CREATE TABLE jobs_v2 (
    id TEXT NOT NULL PRIMARY KEY, submission_key TEXT UNIQUE NOT NULL,
    correlation TEXT NOT NULL, release_id TEXT NOT NULL, operation TEXT NOT NULL, budget_ms INTEGER NOT NULL,
    deadline_ms INTEGER NOT NULL, state TEXT NOT NULL DEFAULT 'queued'
      CHECK(state IN ('queued','running','cancel_requested','cancelled','expired',
                      'completed','failed','unknown')),
    incarnation TEXT, terminal_ms INTEGER, outcome TEXT,
    CHECK ((state IN ('queued','running','cancel_requested')) = (terminal_ms IS NULL)),
    CHECK ((state IN ('completed','failed')) = (outcome IS NOT NULL)),
    CHECK (state NOT IN ('running','cancel_requested','completed','failed','unknown')
           OR incarnation IS NOT NULL)
  );
  CREATE TRIGGER jobs_v2_transition BEFORE UPDATE OF state ON jobs_v2
  WHEN NOT (
    (OLD.state='queued' AND NEW.state IN ('running','cancelled','expired')) OR
    (OLD.state='running' AND NEW.state IN ('cancel_requested','completed','failed','unknown')) OR
    (OLD.state='cancel_requested' AND NEW.state IN ('completed','failed','unknown')))
  BEGIN SELECT RAISE(ABORT,'illegal job transition'); END;
  """

  @doc "Initialize or reopen a trusted, existing, owner-private directory on a local filesystem."
  def open(directory) when is_binary(directory) do
    with true <- Path.type(directory) == :absolute,
         {:ok, %{type: :directory, mode: mode, uid: uid}} <- File.lstat(directory),
         true <- private?(:os.type(), directory, mode, uid) do
      store = %__MODULE__{directory: directory}

      with :ok <- connection(store, [:readwrite, :create], &initialize/1),
           do: {:ok, store}
    else
      _ -> {:error, :private_directory_required}
    end
  end

  # Reject inherited access and junctions. The caller supplies a trusted local
  # parent. Query ACLs only at open, without embedding a path in source text.
  defp private?({:win32, _}, directory, _, _) do
    script = """
    $ErrorActionPreference = 'Stop'
    $dir = Get-Item -Force -LiteralPath $env:SNAKEPIT_STORE
    if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) {exit 1}
    $acl = Get-Acl -LiteralPath $dir.FullName
    $sid = [Security.Principal.SecurityIdentifier]
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $rules = $acl.GetAccessRules($true, $true, $sid)
    if (!$acl.AreAccessRulesProtected -or $acl.GetOwner($sid) -ne $me -or
        $rules.Count -ne 1 -or $rules[0].IdentityReference -ne $me -or
        $rules[0].AccessControlType -ne 'Allow' -or
        $rules[0].InheritanceFlags -ne 3 -or $rules[0].PropagationFlags -ne 0) {exit 1}
    """

    exe =
      Path.join(System.fetch_env!("SystemRoot"), "System32/WindowsPowerShell/v1.0/powershell.exe")

    match?(
      {_, 0},
      System.cmd(exe, ["-NoProfile", "-NonInteractive", "-Command", script],
        env: [{"SNAKEPIT_STORE", directory}],
        stderr_to_stdout: true
      )
    )
  rescue
    _ -> false
  end

  defp private?({:unix, :linux}, _, mode, uid) do
    with 0 <- Bitwise.band(mode, 0o077),
         {:ok, status} <- File.read("/proc/self/status"),
         [effective] <- Regex.run(~r/^Uid:\s+\d+\s+(\d+)/m, status, capture: :all_but_first) do
      uid == String.to_integer(effective)
    else
      _ -> false
    end
  end

  defp private?(_, _, _, _), do: false

  defp initialize(db) do
    with :ok <- DB.execute(db, "BEGIN IMMEDIATE"),
         {:ok, [[app]]} <- query(db, "PRAGMA application_id", []),
         {:ok, [[version]]} <- query(db, "PRAGMA user_version", []),
         :ok <- schema(db, app, version),
         do: DB.execute(db, "COMMIT")
  end

  defp schema(_, @application_id, 4), do: :ok

  defp schema(db, 0, 0) do
    with {:ok, [[0]]} <- query(db, "SELECT count(*) FROM sqlite_schema", []),
         :ok <- DB.execute(db, @schema) do
      DB.execute(db, "PRAGMA application_id=#{@application_id}; PRAGMA user_version=4")
    else
      _ -> {:error, :job_store_initialization_failed}
    end
  end

  defp schema(_, _, _), do: {:error, :unsupported_job_store}

  defp new_trace do
    %Snakepit.Core.Trace{
      trace_id: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
      span_id: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    }
  end

  @doc "Trusted-dynamic prototype only. Contract-bound durable admission is deferred; identical submissions retain their original job ID."
  def submit(store, key, release_id, operation, budget_ms, trace \\ new_trace()) do
    with true <- store.principal == Snakepit.Core.Principal.local(),
         :ok <- Snakepit.Core.Trace.validate(trace),
         true <- Contract.id?(key),
         true <- Contract.id?(release_id) and not String.contains?(release_id, <<0>>),
         true <- is_integer(budget_ms) and budget_ms in 1..86_400_000,
         :ok <- Operation.validate(operation),
         true <- operation.namespace != "snakepit.resource",
         # Contract-bound durable admission is deferred.
         true <- is_nil(operation.ref),
         false <- live_resource?(operation.payload),
         {:ok, payload} <- Value.encode(operation.payload) do
      encoded =
        JSON.encode!(%{
          namespace: operation.namespace,
          name: operation.name,
          ref: operation.ref,
          payload: payload
        })

      transaction(store, fn db ->
        case query(
               db,
               "SELECT id, release_id, operation, budget_ms FROM jobs_v2 WHERE submission_key=?",
               [
                 key
               ]
             ) do
          {:ok, [[id, ^release_id, ^encoded, ^budget_ms]]} ->
            {:ok, id}

          {:ok, [[id, ^release_id, previous, ^budget_ms]]} ->
            if JSON.decode(previous) == JSON.decode(encoded),
              do: {:ok, id},
              else: {:error, :submission_conflict}

          {:ok, [[_, _, _, _]]} ->
            {:error, :submission_conflict}

          {:ok, []} ->
            insert(db, key, release_id, encoded, budget_ms, trace)

          error ->
            error
        end
      end)
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_job}
    end
  end

  defp insert(db, key, release_id, encoded, budget_ms, trace) do
    id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    correlation =
      Snakepit.Core.Trace.correlation(%{
        trace: trace,
        request_id: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
        attempt_id: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      })

    sql = """
    INSERT INTO jobs_v2(id,submission_key,release_id,operation,budget_ms,deadline_ms,correlation)
    SELECT ?,?,?,?,?,?,? WHERE (SELECT count(*) FROM jobs_v2) < 1024
    RETURNING id
    """

    case query(db, sql, [
           id,
           key,
           release_id,
           encoded,
           budget_ms,
           now() + budget_ms,
           JSON.encode!(correlation)
         ]) do
      {:ok, [[^id]]} -> {:ok, id}
      {:ok, []} -> {:error, :store_full}
      error -> error
    end
  end

  @doc "Read the ID currently retained for a submission key, including terminal jobs."
  def lookup(store, key) do
    if Contract.id?(key) do
      connection(store, :readonly, fn db ->
        case query(db, "SELECT id FROM jobs_v2 WHERE submission_key=?", [key]) do
          {:ok, [[id]]} -> {:ok, id}
          {:ok, []} -> {:error, :job_not_found}
          error -> error
        end
      end)
    else
      {:error, :invalid_job}
    end
  end

  def status(store, id) do
    read(store, id, "state,incarnation,release_id,correlation", fn [
                                                                     state,
                                                                     incarnation,
                                                                     release_id,
                                                                     raw
                                                                   ] ->
      with {:ok, correlation} <- stored_json(raw) do
        {:ok,
         %{
           state: state,
           incarnation: incarnation,
           release_id: release_id,
           correlation: correlation
         }}
      end
    end)
  end

  def result(store, id) do
    read(store, id, "state,outcome", fn
      ["completed", encoded] -> with {:ok, value} <- stored_json(encoded), do: Value.decode(value)
      ["failed", encoded] -> with {:ok, error} <- stored_json(encoded), do: {:error, error}
      [state, _] -> {:error, state}
    end)
  end

  defp stored_json(encoded) do
    case JSON.decode(encoded) do
      {:ok, value} -> {:ok, value}
      _ -> {:error, :invalid_stored_result}
    end
  end

  def cancel(store, id) when is_binary(id) do
    sql = """
    UPDATE jobs_v2 SET state=CASE state WHEN 'queued' THEN 'cancelled' ELSE 'cancel_requested' END,
    terminal_ms=CASE state WHEN 'queued' THEN ? END WHERE id=? AND state IN ('queued','running')
    """

    transaction(store, fn db ->
      with {:ok, []} <- query(db, sql, [now(), id]),
           do: row(db, id, "state", fn [state] -> {:ok, state} end)
    end)
  end

  def cancel(_, _), do: {:error, :invalid_job}

  @doc "Forget terminal records older than seven days, including their submission keys."
  def prune(store) do
    connection(store, :readwrite, fn db ->
      query(db, "DELETE FROM jobs_v2 WHERE terminal_ms <= ?", [now() - 7 * 86_400_000])
    end)
  end

  defp read(store, id, columns, decode),
    do: connection(store, :readonly, &row(&1, id, columns, decode))

  defp row(db, id, columns, decode) when is_binary(id) do
    case query(db, "SELECT #{columns} FROM jobs_v2 WHERE id=?", [id]) do
      {:ok, [row]} -> decode.(row)
      {:ok, []} -> {:error, :job_not_found}
      error -> error
    end
  end

  defp row(_, _, _, _), do: {:error, :invalid_job}

  defp live_resource?(%Handle{}), do: true
  defp live_resource?(%Value.Extension{value: value}), do: live_resource?(value)

  defp live_resource?(map) when is_map(map) and not is_struct(map),
    do: Enum.any?(map, fn {_, value} -> live_resource?(value) end)

  defp live_resource?(list) when is_list(list), do: Enum.any?(list, &live_resource?/1)
  defp live_resource?(_), do: false

  defp transaction(store, fun) do
    connection(store, :readwrite, fn db ->
      with :ok <- DB.execute(db, "BEGIN IMMEDIATE"),
           {:ok, _} = result <- fun.(db),
           :ok <- DB.execute(db, "COMMIT"),
           do: result

      # Closing rolls back every uncommitted write, including a failed COMMIT.
    end)
  end

  defp connection(%__MODULE__{directory: dir}, mode, fun) do
    with {:ok, db} <- DB.open(Path.join(dir, "jobs.sqlite3"), mode: mode) do
      try do
        with :ok <- DB.execute(db, "PRAGMA busy_timeout=5000; PRAGMA synchronous=FULL"),
             do: fun.(db)
      after
        DB.close(db)
      end
    end
  end

  defp query(db, sql, args) do
    with {:ok, statement} <- DB.prepare(db, sql) do
      try do
        with :ok <- DB.bind(statement, args), do: DB.fetch_all(db, statement)
      after
        DB.release(db, statement)
      end
    end
  end

  defp now, do: System.system_time(:millisecond)
end
