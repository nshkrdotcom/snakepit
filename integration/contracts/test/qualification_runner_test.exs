defmodule Foundation.QualificationRunnerTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.{Codecs, Foundation}
  alias Snakepit.Qualification.Packages.Files

  defp report do
    %{"schema" => "snakepit.foundation.assertions/1", "tests" => 1, "failures" => 0,
      "skipped" => 0, "witnesses" => ["required"], "case_ids" => ["Module.actual_test"], "properties" => [], "seed" => 41,
      "resource_ownership" => %{"state" => "clear", "capacity" => 4, "charged" => 0, "records" => []}}
  end
  test "no missing, skipped, duplicated, failed or unsupported result can satisfy a positive assertion" do
    assert :ok = Foundation.validate_assertions!(report(), ["required"])
    for changed <- [Map.put(report(), "tests", 0), Map.put(report(), "skipped", 1),
      Map.put(report(), "failures", 1), Map.put(report(), "witnesses", []),
      Map.put(report(), "witnesses", ["required", "required"]),
      Map.put(report(), "case_ids", []), Map.put(report(), "properties", [%{"family" => "invented"}]),
      Map.put(report(), "resource_ownership", %{"state" => "unresolved", "capacity" => 4, "charged" => 1, "records" => []}),
      Map.put(report(), "resource_ownership", %{"state" => "live", "capacity" => 4, "charged" => 1, "records" => []}),
      Map.put(report(), "resource_ownership", %{"state" => "clear", "capacity" => 4, "charged" => 0, "records" => [%{"invented" => true}]}),
      Map.put(report(), "unsupported", true)] do
      assert_raise ArgumentError, fn -> Foundation.validate_assertions!(changed, ["required"]) end
    end
  end
  test "every three-language probe must consume exactly one identified case in order" do
    rows = [%{"name" => "one"}, %{"name" => "two"}]
    actual = [%{"name" => "one", "accepted" => false}, %{"name" => "two", "accepted" => true, "frame_hex" => "00"}]
    line = fn values -> Enum.map_join(values, "\n", &JSON.encode!/1) <> "\n" end
    assert Codecs.validate_probe!(line.(actual), rows) == actual
    for changed <- [tl(actual), Enum.reverse(actual), actual ++ [hd(actual)],
      [%{"name" => "one", "accepted" => "unsupported"}, List.last(actual)],
      [Map.put(hd(actual), "skip", true), List.last(actual)]] do
      assert_raise ArgumentError, fn -> Codecs.validate_probe!(line.(changed), rows) end
    end
  end
  test "mutation histories retain all authored vectors and exactly 512 seed-labelled cases" do
    corpus = Path.expand("../../../contracts/frame-vectors.json", __DIR__) |> Files.read_json()
    first = Codecs.rows(corpus["vectors"], 41)
    assert first == Codecs.rows(corpus["vectors"], 41)
    refute first == Codecs.rows(corpus["vectors"], 42)
    assert length(first) == length(corpus["vectors"]) + 512
    assert length(Enum.uniq_by(first, & &1["name"])) == length(first)
    assert Enum.count(first, &is_nil(&1["expected"])) == 512
  end
end
