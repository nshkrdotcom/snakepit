defmodule PackageNeutralExecutor do
  @behaviour Snakepit.Core.Executor
  alias Snakepit.Core.{Outcome, Request}
  def invoke(_target, %Request{requirements: nil, scope: nil} = request, []) do
    Outcome.completed(request, request.operation.payload)
  end
  def invoke(_target, request, _), do: Outcome.rejected(request, :requirements_unsatisfied)
end

alias Snakepit.Core.{Executor, Operation, Outcome, Request, Target, Trace}
{options, [], []} = OptionParser.parse(System.argv(), strict: [graph: :string, inputs: :string])
"neutral" = Keyword.fetch!(options, :graph)
target = %Target{authority_id: "package-consumer", selector: {:backend, "neutral"}}
request = %Request{
  request_id: "package-request", attempt_id: "package-attempt", budget_ms: 1000,
  trace: %Trace{trace_id: String.duplicate("1", 32), span_id: String.duplicate("2", 16)},
  operation: %Operation{namespace: "package", name: "copy", payload: %{"value" => [7, "sdk", true]}}
}
:ok = Executor.check(PackageNeutralExecutor.module_info(:exports), :invoke)
result = PackageNeutralExecutor.invoke(target, request, [])
true = Outcome.valid_for?(result, request)
%Outcome{status: :completed, worker: nil, value: %{"value" => [7, "sdk", true]}} = result
for app <- [:sub, :sub_core, :snakepit, :snakepit_pool, :snakepit_runtime,
            :snakepit_sub, :snakepit_sub_ind, :snakebridge, :snakebridge_observer] do
  unless :code.lib_dir(app) == {:error, :bad_name}, do: raise("unselected package present: #{app}")
end
IO.puts("FOUNDATION_WITNESS=" <> JSON.encode!(%{graph: "neutral", state: "executed_passed", invocation: "completed"}))
