defmodule Foundation.SourceIdentityTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.{Source, Packages.Files}

  defp row(path, mode, bytes), do: %{"path" => path, "type" => "file", "mode" => mode,
    "bytes" => byte_size(bytes), "sha256" => Files.sha(bytes)}

  test "delivery identity uses the exact Git-normalized path mode hash formula" do
    entries = [row(".hidden", "0o644", "a"), row("bin/runner", "0o755", "b")]
    expected = Enum.map(entries, fn entry ->
      entry["path"] <> "\t" <> entry["mode"] <> "\t" <> entry["sha256"] <> "\n"
    end) |> IO.iodata_to_binary() |> Files.sha()
    assert Source.hash(entries) == expected
    assert Source.hash(Enum.reverse(entries)) == expected
    refute Source.hash([hd(entries), Map.put(List.last(entries), "mode", "0o644")]) == expected
  end

  test "Windows mode intent never weakens complete path byte and type identity" do
    expected = [row("bin/runner", "0o755", "payload")]
    windows = [row("bin/runner", "0o644", "payload")]
    assert Source.compare!(windows, expected, :windows)
    assert_raise MatchError, fn -> Source.compare!(windows, expected, :posix) end
    for changed <- [[row("bin/runner", "0o644", "changed")], [],
        windows ++ [row("unlisted", "0o644", "added")],
        [Map.put(hd(windows), "type", "symlink")]] do
      assert_raise MatchError, fn -> Source.compare!(changed, expected, :windows) end
    end
  end

  test "safe names include hidden legal source but reject aliases collisions and parent files" do
    assert Source.entries!([row(".github/policy", "0o644", "legal")]) != []
    for rows <- [[row("../escape", "0o644", "x")], [row("CON.txt", "0o644", "x")],
      [row("a", "0o644", "x"), row("a/b", "0o644", "x")],
      [row("A/x", "0o644", "x"), row("a/y", "0o644", "x")]] do
      assert_raise MatchError, fn -> Source.entries!(rows) end
    end
  end
end
