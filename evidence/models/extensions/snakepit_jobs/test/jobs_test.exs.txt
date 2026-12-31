defmodule Snakepit.JobsTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Handle, Operation}
  alias Snakepit.Jobs

  setup %{tmp_dir: directory} do
    on_exit(fn -> File.rm_rf!(directory) end)

    if match?({:win32, _}, :os.type()) do
      script = """
      $ErrorActionPreference = 'Stop'
      $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
      $acl = [Security.AccessControl.DirectorySecurity]::new()
      $acl.SetOwner($me)
      $acl.SetAccessRuleProtection($true, $false)
      $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($me, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
      Set-Acl -LiteralPath $env:SNAKEPIT_STORE -AclObject $acl
      """

      {_, 0} =
        System.cmd("powershell.exe", ["-NoProfile", "-NonInteractive", "-Command", script],
          env: [{"SNAKEPIT_STORE", directory}]
        )
    else
      File.chmod!(directory, 0o700)
    end

    {:ok, store} = Jobs.open(directory)
    %{store: store, operation: %Operation{namespace: "app.example/1", name: "work", payload: %{}}}
  end

  @tag :tmp_dir
  test "reject a nonprivate directory before creating the store", %{tmp_dir: dir} do
    child = Path.join(dir, "inherited")
    File.mkdir!(child)

    if match?({:unix, _}, :os.type()) do
      File.chmod!(child, 0o755)
      link = Path.join(dir, "alias")
      File.ln_s!(dir, link)
      assert {:error, :private_directory_required} = Jobs.open(link)
    end

    assert {:error, :private_directory_required} = Jobs.open(child)
    assert File.ls!(child) == []
  end

  @tag :tmp_dir
  test "concurrent submitters agree on one ID after commit", %{store: store, operation: op} do
    results = 1..8 |> Task.async_stream(fn _ -> Jobs.submit(store, "stable", "A", op, 60_000) end)
    assert [{:ok, {:ok, id}}] = Enum.uniq(results)
    assert {:ok, %{state: "queued", release_id: "A"}} = Jobs.status(store, id)
    assert {:error, :submission_conflict} = Jobs.submit(store, "stable", "A", op, 60_001)
    assert {:error, :submission_conflict} = Jobs.submit(store, "stable", "B", op, 60_000)
    assert {:ok, "cancelled"} = Jobs.cancel(store, id)
    assert {:ok, "cancelled"} = Jobs.cancel(store, id)
    assert {:error, "cancelled"} = Jobs.result(store, id)
    assert {:ok, ^id} = Jobs.submit(store, "stable", "A", op, 60_000)
    assert {:error, :job_not_found} = Jobs.result(store, "missing")
  end

  @tag :tmp_dir
  test "submission identity preserves signed zero and canonical map values", %{
    store: store,
    operation: op
  } do
    pairs = [{"zero", -0.0} | for(i <- 1..40, do: {"item-#{i}", i})]
    original = %{op | payload: Map.new(pairs)}
    reordered = %{op | payload: pairs |> Enum.reverse() |> Map.new()}
    changed = %{op | payload: Map.put(original.payload, "zero", 0.0)}

    assert {:ok, id} = Jobs.submit(store, "values", "A", original, 1_000)
    assert {:ok, ^id} = Jobs.submit(store, "values", "A", reordered, 1_000)
    assert {:ok, before_conflict} = Jobs.status(store, id)

    assert {:error, :submission_conflict} =
             Jobs.submit(store, "values", "A", changed, 1_000)

    assert {:ok, ^before_conflict} = Jobs.status(store, id)
    assert {:ok, ^id} = Jobs.lookup(store, "values")
    assert {:ok, ^id} = Jobs.submit(store, "values", "A", original, 1_000)
  end

  @tag :tmp_dir
  test "reject scoped data before durable acceptance", %{store: store, operation: op} do
    handle =
      struct!(Handle, %{
        authority_id: "a",
        authority_epoch: "e",
        domain_id: "w",
        domain_epoch: "i",
        scope_id: "s",
        scope_generation: 0,
        owner_id: "o",
        id: "h",
        kind: "object"
      })

    assert {:error, :invalid_job} = Jobs.submit(store, "k", "A", %{op | payload: [handle]}, 100)

    assert {:error, :invalid_job} =
             Jobs.submit(store, "k", "A", %{op | namespace: "snakepit.resource"}, 100)

    assert {:ok, _} = Jobs.submit(store, "k", "A", op, 100)
  end

  @tag :tmp_dir
  test "unknown store versions block clients", %{store: store} do
    {:ok, db} = Exqlite.Sqlite3.open(Path.join(store.directory, "jobs.sqlite3"))
    :ok = Exqlite.Sqlite3.execute(db, "PRAGMA user_version=99")
    :ok = Exqlite.Sqlite3.close(db)
    assert {:error, :unsupported_job_store} = Jobs.open(store.directory)
  end
end
