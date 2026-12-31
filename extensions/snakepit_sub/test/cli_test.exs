defmodule Snakepit.Sub.CLITest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Admission, Deployment, Error, Operation, Outcome, Principal, Request, Target, Trace}
  alias Snakepit.Sub.CLI
  alias SubCore.Contract.Result

  defmodule Codec do
    @behaviour Snakepit.Sub.CLI
    def argv(_), do: {:ok, []}
    def decode(result, stdout) do
      send(self(), {:decoded, result.root_exit, stdout})
      {:ok, %{"exit" => inspect(result.root_exit), "output" => stdout}}
    end
  end
  defmodule RaisingCodec do
    @behaviour Snakepit.Sub.CLI
    def argv(_) do
      send(self(), :argv_entered)
      raise "trusted preflight failed before acquisition"
    end
    def decode(_, _), do: raise("decoder must not enter after preflight failure")
  end
  defp result do
    %Result{id: <<1::128>>, incarnation: <<2::128>>, root_exit: {:code, 0},
      containment_requested: :group, containment_actual: :group,
      cleanup: {:confirmed, :group}, output_complete?: true}
  end
  defp plan do
    %Deployment{id: "command", authority: "controller", transport: :cli, custody: :sub_direct,
      shape: :one_shot, driver: :executor, isolation: :external, resources: [], representations: [:copy]}
  end
  defp policy(request, authority, access) do
    if access.principal == Principal.local() and access.dispatch.namespace == "app.command/1" do
      {:ok, %Admission.Evidence{authority: authority, deployment_id: "command", bindings: %{}, isolation: :external},
        %Admission.Grant{authority: authority, deployment_id: "command", request: request, access: access}}
    else {:error, Error.new(:admission_denied)} end
  end

  test "nonzero exit and signal remain program evidence after confirmed complete collection" do
    for exit <- [{:code, 0}, {:code, 7}, {:windows_code, 4_294_967_295}, {:signal, 9, nil, false}] do
      assert {:ok, %{"output" => "output"}} = CLI.settle(%{result() | root_exit: exit}, "output", Codec)
      assert_receive {:decoded, ^exit, "output"}
    end
  end

  test "unknown root, incomplete output or wrong cleanup cannot reach the decoder" do
    for invalid <- [%{result() | root_exit: {:unknown, :guardian_lost}},
      %{result() | output_complete?: false}, %{result() | cleanup: {:unconfirmed, :cleanup_timeout, %{}}},
      %{result() | containment_actual: :root}, %{result() | cleanup: {:confirmed, :root}}] do
      assert {:error, %Error{code: :incomplete_command_evidence}} = CLI.settle(invalid, "partial", Codec)
      refute_received {:decoded, _, _}
    end
  end

  test "trusted argv failure is rejected before the single acquisition boundary" do
    executable = Path.expand("definitely-absent-command", __DIR__)
    assert {:ok, options} = CLI.prepare(plan(), executable: executable, codec: RaisingCodec,
      admission_mode: :trusted_dynamic, admission_policy: &policy/3)
    request = %Request{request_id: "request", attempt_id: "attempt", budget_ms: 1000,
      trace: %Trace{trace_id: String.duplicate("1", 32), span_id: String.duplicate("2", 16)},
      operation: %Operation{namespace: "app.command/1", name: "run", payload: nil}}
    target = %Target{authority_id: "controller", selector: {:backend, "command"}}
    assert %Outcome{status: :rejected, error: %Error{code: :invalid_cli_preflight}} = CLI.invoke(target, request, options)
    assert_receive :argv_entered
    refute_received :argv_entered
  end
end
