defmodule Snakepit.Foundation.Formatter do
  @moduledoc false
  use GenServer
  def init(_), do: {:ok, %{tests: 0, failures: 0, skipped: 0, witnesses: [], cases: [], properties: []}}
  def handle_cast({:test_finished, test}, state) do
    passed = is_nil(test.state)
    skipped = match?({:skipped, _}, test.state) or match?({:excluded, _}, test.state)
    witnesses = if passed and is_binary(test.tags[:foundation_witness]),
      do: [test.tags.foundation_witness | state.witnesses], else: state.witnesses
    properties = if passed and is_map(test.tags[:foundation_property]),
      do: [test.tags.foundation_property | state.properties], else: state.properties
    case_id = inspect(test.module) <> "." <> Atom.to_string(test.name)
    {:noreply, %{state | cases: [case_id | state.cases], properties: properties, tests: state.tests + 1, failures: state.failures + if(passed or skipped, do: 0, else: 1),
      skipped: state.skipped + if(skipped, do: 1, else: 0), witnesses: witnesses}}
  end
  def handle_cast({:suite_finished, _}, state) do
    path = System.fetch_env!("SNAKEPIT_FOUNDATION_REPORT")
    File.write!(path, JSON.encode!(%{"schema" => "snakepit.foundation.assertions/1",
      "tests" => state.tests, "failures" => state.failures, "skipped" => state.skipped,
      "witnesses" => Enum.sort(state.witnesses), "case_ids" => Enum.sort(state.cases),
      "properties" => Enum.sort(state.properties), "seed" => ExUnit.configuration()[:seed],
      "resource_ownership" => Snakepit.Qualification.ServiceCapacity.report()}) <> "\n")
    {:noreply, state}
  end
  def handle_cast(_, state), do: {:noreply, state}
end
