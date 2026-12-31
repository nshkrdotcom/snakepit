defmodule Snakepit.Qualification.Source do
  @moduledoc "Complete delivered source identity, separate from semantic FFI inventory and Git HEAD."
  import Bitwise
  alias Snakepit.Qualification.Packages.Files
  @cache ~w(.git __pycache__ .pytest_cache .ruff_cache .mypy_cache .venv _build deps target .elixir_ls build dist)
  @originals %{
    "sub" => {"741bcfb75e3ecea2c9123eb74440445cea1d0cdf", "5b6aefb7d35f27b29135f49230ef0a5628353e1cda938e9a9d0eaf0ec3c5426f"},
    "snakepit" => {"44b62e58442f6665330ded0e17f746c59cc0ff9b", "28afd4beb2006d5f64bcaac8fbbc4fcfe8979377a2227324de53add2e63f2908"},
    "snakebridge" => {"af6f224528904ca443e40bafdef24f5ddd522217", "fac82e766b1480a3404b0f32218170d4e943b58196ad6ca85f92f3f9bd3a8966"}
  }

  def hash(entries) do
    entries |> Enum.sort_by(& &1["path"])
    |> Enum.map(fn entry -> [entry["path"], "\t", entry["mode"], "\t", entry["sha256"], "\n"] end)
    |> IO.iodata_to_binary() |> Files.sha()
  end

  def manifest!(document, repository) do
    Files.keys!(document, ~w(schema repository baseline_head baseline_source_sha256 target_source_sha256 baseline target delta))
    true = document["schema"] == "snake.foundation.source/1" and document["repository"] == repository
    {head, original} = Map.fetch!(@originals, repository)
    true = document["baseline_head"] == head and document["baseline_source_sha256"] == original
    baseline = entries!(document["baseline"])
    target = entries!(document["target"])
    true = hash(baseline) == original and hash(target) == document["target_source_sha256"]
    true = document["delta"] == delta(baseline, target)
    target
  end

  def verify!(repository, descriptor) do
    Files.keys!(descriptor, ~w(root head source_manifest source_sha256))
    {original_head, _} = Map.fetch!(@originals, repository)
    true = descriptor["head"] == original_head and Path.type(descriptor["root"]) == :absolute and
      Files.digest?(descriptor["source_sha256"])
    Files.verify_artifact!(descriptor["source_manifest"])
    document = Files.read_json(descriptor["source_manifest"]["path"])
    expected = manifest!(document, repository)
    true = document["target_source_sha256"] == descriptor["source_sha256"]
    actual = inventory!(descriptor["root"])
    compare!(actual, expected, if(match?({:win32, _}, :os.type()), do: :windows, else: :posix))
    %{"source_sha256" => document["target_source_sha256"], "files" => length(expected),
      "bytes_and_types" => "observed_complete",
      "mode_evidence" => if(match?({:win32, _}, :os.type()),
        do: "pinned_delivery_manifest_intent; Windows executable bits not inferred; Q29 staged Git modes remain separate",
        else: "observed_posix_executable_bit")}
  end

  def entries!(entries) do
    true = is_list(entries) and length(entries) in 1..20_000
    true = entries == Enum.sort_by(entries, & &1["path"])
    true = Enum.sum(Enum.map(entries, & &1["bytes"])) <= 1_073_741_824
    paths = Enum.map(entries, fn entry ->
      Files.keys!(entry, ~w(path type mode bytes sha256))
      true = entry["type"] == "file" and entry["mode"] in ~w(0o644 0o755)
      true = is_integer(entry["bytes"]) and entry["bytes"] in 0..134_217_728 and Files.digest?(entry["sha256"])
      safe!(entry["path"])
    end)
    true = Enum.uniq_by(paths, &String.downcase/1) == paths
    components = Enum.flat_map(paths, fn path ->
      parts = String.split(path, "/")
      for count <- 1..length(parts), do: parts |> Enum.take(count) |> Enum.join("/")
    end) |> Enum.uniq()
    true = length(Enum.uniq_by(components, &String.downcase/1)) == length(components)
    for path <- paths do
      parts = String.split(path, "/")
      parents = if length(parts) > 1, do: for(count <- 1..(length(parts)-1), do: parts |> Enum.take(count) |> Enum.join("/")), else: []
      true = Enum.all?(parents, &(&1 not in paths))
    end
    entries
  end

  def inventory!(root) do
    root = Path.expand(root)
    check_root!(root)
    walk(root, "", 0, []) |> Enum.sort_by(& &1["path"]) |> entries!()
  end

  def compare!(actual, expected, :posix), do: true = actual == expected
  def compare!(actual, expected, :windows) do
    # The separately pinned delivery describes intended executable modes. This
    # branch observes every actual byte/type and never calls NTFS chmod a Git
    # index proof. DIST-C06's commit-ready index gate remains mandatory.
    true = Enum.map(actual, &Map.delete(&1, "mode")) == Enum.map(expected, &Map.delete(&1, "mode"))
  end

  defp walk(root, relative, depth, rows) do
    true = depth <= 64 and length(rows) <= 20_000
    names = File.ls!(Path.join(root, relative)) |> Enum.sort()
    true = length(names) <= 20_000 and length(Enum.uniq_by(names, &String.downcase/1)) == length(names)
    Enum.reduce(names, rows, fn name, acc ->
      path = if relative == "", do: name, else: relative <> "/" <> name
      case File.lstat!(Path.join(root, path)) do
        %{type: :directory} ->
          if name in @cache or String.ends_with?(name, ".egg-info"), do: acc, else: walk(root, path, depth+1, acc)
        %{type: :regular, mode: mode, size: size} when size <= 134_217_728 ->
          bytes = Files.read(Path.join(root, path), 134_217_728)
          true = byte_size(bytes) == size
          [%{"path" => safe!(path), "type" => "file", "mode" => if((mode &&& 0o111) == 0, do: "0o644", else: "0o755"),
            "bytes" => size, "sha256" => Files.sha(bytes)} | acc]
        _ -> raise ArgumentError, "nonregular or linked governed source"
      end
    end)
  end

  defp check_root!(root) do
    %{type: :directory} = File.lstat!(root)
    parent = Path.dirname(root)
    if parent != root, do: check_root!(parent)
    :ok
  end

  defp safe!(path) do
    true = is_binary(path) and byte_size(path) in 1..4096 and Regex.match?(~r/\A[\x20-\x7e]+\z/, path)
    false = String.contains?(path, ["\\", ":", "\t", "\r", "\n", "\"", "<", ">", "|", "?", "*"])
    parts = String.split(path, "/")
    true = String.downcase(hd(parts)) != ".git"
    for part <- parts do
      true = part not in ["", ".", ".."] and not String.ends_with?(part, [".", " "])
      false = Regex.match?(~r/\A(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|\z)/i, part)
    end
    path
  end

  defp delta(before, after_rows) do
    old = Map.new(before, &{&1["path"], &1})
    new = Map.new(after_rows, &{&1["path"], &1})
    (Map.keys(old) ++ Map.keys(new)) |> Enum.uniq() |> Enum.sort()
    |> Enum.flat_map(fn path ->
      a = old[path]; b = new[path]
      if a == b, do: [], else: [%{"path" => path, "action" => cond do is_nil(a) -> "add"; is_nil(b) -> "delete"; true -> "replace" end,
        "old" => a, "new" => b}]
    end)
    |> Enum.sort_by(fn row ->
      depth = length(String.split(row["path"], "/"))
      if row["action"] == "delete", do: {0, -depth, row["path"]}, else: {1, depth, row["path"]}
    end)
  end
end
