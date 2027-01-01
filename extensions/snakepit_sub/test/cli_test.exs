defmodule Snakepit.Sub.CLITest do
  use ExUnit.Case, async: true

  alias Snakepit.Core.{
    Admission,
    Deployment,
    Error,
    Operation,
    Outcome,
    Principal,
    Request,
    Target,
    Trace
  }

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
    %Result{
      id: <<1::128>>,
      incarnation: <<2::128>>,
      root_exit: {:code, 0},
      containment_requested: :group,
      containment_actual: :group,
      cleanup: {:confirmed, :group},
      output_complete?: true
    }
  end

  defp plan do
    %Deployment{
      id: "command",
      authority: "controller",
      transport: :cli,
      custody: :sub_direct,
      shape: :one_shot,
      driver: :executor,
      isolation: :external,
      resources: [],
      representations: [:copy]
    }
  end

  defp policy(request, authority, access) do
    if access.principal == Principal.local() and access.dispatch.namespace == "app.command/1" do
      {:ok,
       %Admission.Evidence{
         authority: authority,
         deployment_id: "command",
         bindings: %{},
         isolation: :external
       },
       %Admission.Grant{
         authority: authority,
         deployment_id: "command",
         request: request,
         access: access
       }}
    else
      {:error, Error.new(:admission_denied)}
    end
  end

  test "nonzero exit and signal remain program evidence after confirmed complete collection" do
    for exit <- [{:code, 0}, {:code, 7}, {:windows_code, 4_294_967_295}, {:signal, 9, nil, false}] do
      assert {:ok, %{"output" => "output"}} =
               CLI.settle(%{result() | root_exit: exit}, "output", Codec)

      assert_receive {:decoded, ^exit, "output"}
    end
  end

  test "unknown root, incomplete output or wrong cleanup cannot reach the decoder" do
    for invalid <- [
          %{result() | root_exit: {:unknown, :guardian_lost}},
          %{result() | output_complete?: false},
          %{result() | cleanup: {:unconfirmed, :cleanup_timeout, %{}}},
          %{result() | containment_actual: :root},
          %{result() | cleanup: {:confirmed, :root}}
        ] do
      assert {:error, %Error{code: :incomplete_command_evidence}} =
               CLI.settle(invalid, "partial", Codec)

      refute_received {:decoded, _, _}
    end
  end

  test "trusted argv failure is rejected before the single acquisition boundary" do
    executable = Path.expand("definitely-absent-command", __DIR__)

    assert {:ok, options} =
             CLI.prepare(plan(),
               executable: executable,
               codec: RaisingCodec,
               admission_mode: :trusted_dynamic,
               admission_policy: &policy/3
             )

    request = %Request{
      request_id: "request",
      attempt_id: "attempt",
      budget_ms: 1000,
      trace: %Trace{trace_id: String.duplicate("1", 32), span_id: String.duplicate("2", 16)},
      operation: %Operation{namespace: "app.command/1", name: "run", payload: nil}
    }

    target = %Target{authority_id: "controller", selector: {:backend, "command"}}

    assert %Outcome{status: :rejected, error: %Error{code: :invalid_cli_preflight}} =
             CLI.invoke(target, request, options)

    assert_receive :argv_entered
    refute_received :argv_entered
  end

  test "remote CLI validates the exact agent2 profile and bounded arguments before collection" do
    route = %{
      address: "127.0.0.1",
      port: 41001,
      data_address: "127.0.0.1",
      data_port: 41002,
      server_name: "agent.fixture.invalid",
      certfile: Path.expand("controller.pem", __DIR__),
      keyfile: Path.expand("controller.key", __DIR__),
      cacertfile: Path.expand("ca.pem", __DIR__),
      profiles: %{"command" => String.duplicate("a", 64)}
    }

    assert {:ok, client} =
             SubRemote.client(
               route: {:agent, "fixture-agent"},
               routes: %{"fixture-agent" => route}
             )

    remote = %{client: client, namespace: <<1::128>>, profile: "command"}

    options = [
      codec: Codec,
      remote: remote,
      admission_mode: :trusted_dynamic,
      admission_policy: &policy/3
    ]

    assert {:ok, _} = CLI.prepare(plan(), options)

    for invalid <- [
          Keyword.put(options, :remote, %{remote | namespace: <<0::128>>}),
          Keyword.put(options, :remote, %{remote | profile: "unapproved"}),
          Keyword.put(options, :spawn_options, cwd: Path.expand(__DIR__)),
          Keyword.put(options, :argv, List.duplicate("x", 257)),
          Keyword.put(options, :argv, [String.duplicate("x", 65_537)]),
          Keyword.put(options, :argv, List.duplicate(String.duplicate("x", 65_536), 4))
        ] do
      assert {:error, %Error{code: :invalid_cli_configuration}} = CLI.prepare(plan(), invalid)
    end
  end
end
