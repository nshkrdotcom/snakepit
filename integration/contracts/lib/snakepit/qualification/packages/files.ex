defmodule Snakepit.Qualification.Packages.Files do
  @moduledoc false
  import Bitwise
  @file_limit 134_217_728
  @tree_limit 1_073_741_824
  @member_limit 20_000
  @source_cache_parts ~w(.git __pycache__ .pytest_cache .ruff_cache .mypy_cache .venv _build deps target .elixir_ls build dist)
  def fail(reason), do: raise(ArgumentError, reason)
  def sha(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
  def digest?(s), do: is_binary(s) and Regex.match?(~r/\A[0-9a-f]{64}\z/, s)

  def json(bytes) when byte_size(bytes) <= 16_777_216 do
    {v, :root, rest} =
      :json.decode(bytes, :root, %{
        null: nil,
        object_start: fn _ -> %{} end,
        object_push: fn k, v, m ->
          if Map.has_key?(m, k), do: fail("duplicate JSON key")
          Map.put(m, k, v)
        end,
        object_finish: fn m, parent -> {m, parent} end
      })

    if String.trim(rest) != "", do: fail("trailing JSON")
    v
  end

  def json(_), do: fail("JSON exceeds limit")
  def read_json(path), do: read(path, 16_777_216) |> json()

  def write_json(path, value) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, JSON.encode!(value) <> "\n")
  end

  def keys!(m, keys) do
    unless is_map(m) and Enum.sort(Map.keys(m)) == Enum.sort(keys),
      do: fail("unexpected input keys")

    m
  end

  def safe!(p) do
    p = if is_list(p), do: List.to_string(p), else: p
    parts = if is_binary(p), do: String.split(p, "/"), else: []

    unless is_binary(p) and byte_size(p) in 1..4096 and Regex.match?(~r/\A[\x20-\x7e]+\z/, p) and
             not String.contains?(p, ["\\", ":", "\"", "<", ">", "|", "?", "*"]) and
             Enum.all?(parts, fn part ->
               part not in ["", ".", ".."] and not String.ends_with?(part, [".", " "]) and
                 not Regex.match?(~r/\A(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|\z)/i, part)
             end),
           do: fail("unsafe package path")

    p
  end

  def unique!(paths) do
    Enum.each(paths, &safe!/1)

    if length(paths) != length(Enum.uniq(Enum.map(paths, &String.downcase/1))),
      do: fail("duplicate/case-colliding package members")

    set = MapSet.new(paths)
    canonical = Enum.flat_map(paths, fn p -> [p | ancestors(p)] end) |> Enum.uniq()

    if length(canonical) != length(Enum.uniq_by(canonical, &String.downcase/1)),
      do: fail("case-colliding package directory components")

    Enum.each(paths, fn p ->
      ancestors(p)
      |> Enum.each(fn a ->
        if MapSet.member?(set, a), do: fail("package file/parent collision")
      end)
    end)
  end

  defp ancestors(path) do
    parts = String.split(path, "/")
    for n <- 1..length(parts), n < length(parts), do: Enum.take(parts, n) |> Enum.join("/")
  end

  def checked_root!(root) do
    root = Path.expand(root)

    Enum.reduce(Path.split(root), "", fn part, acc ->
      p = if acc == "", do: part, else: Path.join(acc, part)
      unless File.lstat!(p).type == :directory, do: fail("linked or missing package root")
      p
    end)

    root
  end

  def within!(root, relative) do
    relative = safe!(relative)
    checked_root!(root)

    Enum.each(ancestors(relative), fn parent ->
      case File.lstat(Path.join(root, parent)) do
        {:ok, %{type: :directory}} -> :ok
        {:error, :enoent} -> :ok
        _ -> fail("linked package ancestor")
      end
    end)

    Path.join(root, relative)
  end

  def read(path, limit \\ @file_limit) do
    %{type: :regular, size: n} = File.lstat!(path)
    if n > limit, do: fail("package file exceeds bound")

    File.open!(path, [:read, :binary], fn io ->
      body =
        case IO.binread(io, limit + 1) do
          :eof -> ""
          bytes -> bytes
        end

      unless is_binary(body) and byte_size(body) == n,
        do: fail("file changed during bounded read")

      body
    end)
  end

  def fresh!(path) do
    unless Path.type(path) == :absolute, do: fail("output directory must be absolute")
    checked_root!(Path.dirname(path))
    if File.exists?(path), do: fail("output directory must be fresh")
    File.mkdir!(path)
    path
  end

  def files(root, excluded \\ [], prefix \\ "") do
    File.ls!(Path.join(root, prefix))
    |> Enum.sort()
    |> Enum.flat_map(fn name ->
      p = if prefix == "", do: name, else: prefix <> "/" <> name

      if Enum.any?(excluded, fn e -> p == e or String.starts_with?(p, e <> "/") end) do
        []
      else
        case File.lstat!(Path.join(root, p)) do
          %{type: :directory} -> files(root, excluded, p)
          %{type: :regular} -> [safe!(p)]
          _ -> fail("symlink or special package source: #{p}")
        end
      end
    end)
  end

  def inventory(root, excludes \\ []) do
    inventory_paths(root, files(root, excludes))
  end

  defp inventory_paths(root, paths) do
    paths = Enum.sort(paths)
    unique!(paths)
    if length(paths) > @member_limit, do: fail("package member count exceeded")

    entries =
      Enum.map(paths, fn p ->
        f = Path.join(root, p)
        s = File.lstat!(f)
        b = read(f)

        %{
          "path" => p,
          "mode" => if((s.mode &&& 0o111) == 0, do: "0o644", else: "0o755"),
          "bytes" => byte_size(b),
          "sha256" => sha(b)
        }
      end)

    if Enum.sum(Enum.map(entries, & &1["bytes"])) > @tree_limit,
      do: fail("package tree exceeds bound")

    entries
  end

  def tree_hash(entries),
    do:
      entries
      |> Enum.map(fn e -> [e["path"], "\t", e["mode"], "\t", e["sha256"], "\n"] end)
      |> IO.iodata_to_binary()
      |> sha()

  def source_inventory(root) do
    checked_root!(root)
    inventory_paths(root, source_files(root, ""))
  end

  defp source_files(root, prefix) do
    File.ls!(Path.join(root, prefix))
    |> Enum.sort()
    |> Enum.flat_map(fn name ->
      p = if prefix == "", do: name, else: prefix <> "/" <> name

      case File.lstat!(Path.join(root, p)) do
        %{type: :directory} ->
          if name in @source_cache_parts or String.ends_with?(name, ".egg-info"),
            do: [],
            else: source_files(root, p)

        %{type: :regular} ->
          [safe!(p)]

        _ ->
          fail("symlink or special source: #{p}")
      end
    end)
  end

  def copy_files!(src, dst, paths) do
    unique!(paths)

    Enum.each(paths, fn p ->
      from = within!(src, p)
      to = within!(dst, p)
      b = read(from)
      File.mkdir_p!(Path.dirname(to))
      File.write!(to, b, [:exclusive])
      File.chmod!(to, if((File.lstat!(from).mode &&& 0o111) == 0, do: 0o644, else: 0o755))
    end)
  end

  def copy_tree!(src, dst, exclude \\ []) do
    File.mkdir_p!(dst)
    copy_files!(src, dst, files(src, exclude))
  end

  def copy_source!(src, dst) do
    File.mkdir_p!(dst)
    copy_files!(src, dst, Enum.map(source_inventory(src), & &1["path"]))
  end

  def verify_inventory!(root, expected) do
    compare_inventory!(inventory(root), expected)
    :ok
  end

  def verify_source!(root, expected) do
    compare_inventory!(source_inventory(root), expected)
    :ok
  end

  defp compare_inventory!(actual, expected) do
    strip = fn entries -> Enum.map(entries, &Map.delete(&1, "mode")) end

    equal =
      if match?({:win32, _}, :os.type()),
        do: strip.(actual) == strip.(expected),
        else: actual == expected

    unless equal, do: fail("source/extracted package changed")
  end

  def mode_evidence,
    do:
      if(match?({:win32, _}, :os.type()),
        do:
          "reviewed_manifest_intent; Windows bytes/types observed; archive modes separately inspected",
        else: "observed_posix_executable_bit"
      )

  def artifact(path),
    do: %{
      "path" => Path.expand(path),
      "bytes" => File.stat!(path).size,
      "sha256" => sha(read(path))
    }

  def verify_artifact!(a) do
    keys!(a, ~w(path bytes sha256))
    if artifact(a["path"]) != a, do: fail("artifact byte identity changed")
    :ok
  end

  # Bound decompression before storing each produced chunk. The archive readers
  # below see only a fully bounded byte string and a finite member inventory.
  def gunzip(bytes) when byte_size(bytes) <= @file_limit do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, 31)
      {parts, size} = inflate(z, bytes, [], 0)
      :ok = :zlib.inflateEnd(z)
      if size > @tree_limit, do: fail("decompressed archive exceeds bound")
      parts |> Enum.reverse() |> IO.iodata_to_binary()
    after
      :zlib.close(z)
    end
  end

  defp inflate(z, data, acc, size) do
    case :zlib.safeInflate(z, data) do
      {status, out} when status in [:continue, :finished] ->
        n = IO.iodata_length(out)
        if size + n > @tree_limit, do: fail("decompressed archive exceeds bound")

        if status == :finished,
          do: {[out | acc], size + n},
          else: inflate(z, <<>>, [out | acc], size + n)
    end
  end

  def tar_entries(bytes) do
    {:ok, rows} = :erl_tar.table({:binary, bytes}, [:verbose])
    if length(rows) > @member_limit, do: fail("too many tar members")

    entries =
      Enum.map(rows, fn {name, type, size, _mtime, mode, _uid, _gid} ->
        p = name |> List.to_string() |> String.trim_trailing("/") |> safe!()

        unless type in [:regular, :directory] and size <= @file_limit,
          do: fail("unsafe tar member type/size")

        %{path: p, type: type, bytes: size, mode: mode}
      end)

    names = Enum.map(entries, & &1.path)

    if length(names) != length(Enum.uniq(Enum.map(names, &String.downcase/1))),
      do: fail("duplicate tar names")

    components = Enum.flat_map(names, &[&1 | ancestors(&1)]) |> Enum.uniq()

    if length(components) != length(Enum.uniq_by(components, &String.downcase/1)),
      do: fail("case-colliding tar directory components")

    regular = entries |> Enum.filter(&(&1.type == :regular)) |> MapSet.new(& &1.path)

    Enum.each(names, fn p ->
      if Enum.any?(ancestors(p), &MapSet.member?(regular, &1)),
        do: fail("tar file/directory collision")
    end)

    unique!(entries |> Enum.filter(&(&1.type == :regular)) |> Enum.map(& &1.path))

    if Enum.sum(Enum.map(entries, & &1.bytes)) > @tree_limit,
      do: fail("tar exceeds expanded limit")

    entries
  end

  def extract_tar!(archive, dest, compressed? \\ true) do
    bytes = read(archive)
    bytes = if compressed?, do: gunzip(bytes), else: bytes
    entries = tar_entries(bytes)
    {:ok, members} = :erl_tar.extract({:binary, bytes}, [:memory])
    table = Map.new(entries, &{&1.path, &1})
    File.mkdir_p!(dest)

    Enum.each(members, fn {name, body} ->
      p = safe!(List.to_string(name))
      e = Map.fetch!(table, p)

      unless e.type == :regular and byte_size(body) == e.bytes,
        do: fail("tar content/metadata mismatch")

      path = within!(dest, p)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, body, [:exclusive])
      File.chmod!(path, e.mode &&& 0o777)
    end)

    expected =
      entries |> Enum.filter(&(&1.type == :regular)) |> Enum.map(& &1.path) |> Enum.sort()

    if files(dest) |> Enum.sort() != expected, do: fail("tar extraction member mismatch")
    inventory(dest)
  end
end
