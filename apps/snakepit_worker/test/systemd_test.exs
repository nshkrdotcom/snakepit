defmodule Snakepit.Worker.SystemdTest do
  use ExUnit.Case, async: true
  alias Snakepit.Worker.Systemd

  test "owned launch fixes containment before executing literal argument data" do
    intent = %{
      id: "worker-slot",
      user: "guest-account",
      command: ["/usr/bin/python3", "argument-$VALUE"],
      memory_max_bytes: 1_073_741_824,
      max_tasks: 64
    }

    assert {:ok, plan} = Systemd.plan(intent, record_dir: "/var/lib/snakepit/intents")
    assert plan.control_group == "/system.slice/" <> plan.unit
    assert "--property=ExitType=cgroup" in plan.arguments
    assert "--property=KillMode=control-group" in plan.arguments
    assert "--expand-environment=no" in plan.arguments
    assert "--property=MemoryMax=1073741824" in plan.arguments
    assert "--property=TasksMax=64" in plan.arguments
    assert List.last(plan.arguments) == "argument-$VALUE"
    assert {:ok, same} = Systemd.plan(intent, record_dir: "/var/lib/snakepit/intents")
    assert same == plan

    assert {:error, _} =
             Systemd.plan(%{intent | command: ["python3"]},
               record_dir: "/var/lib/snakepit/intents"
             )

    assert {:error, _} =
             Systemd.plan(Map.delete(intent, :memory_max_bytes),
               record_dir: "/var/lib/snakepit/intents"
             )

    assert {:ok, decoded} =
             Systemd.decode_record(:erlang.term_to_binary(plan.record, [:deterministic]))

    assert decoded == plan.record
  end

  test "a replacement unit incarnation cannot be reclaimed by an old receipt" do
    receipt = %{
      "unit" => "snakepit-safe.service",
      "invocation_id" => "original",
      "description" => "owned-spec",
      "control_group" => "/system.slice/snakepit-safe.service"
    }

    current = %{
      "Id" => "snakepit-safe.service",
      "InvocationID" => "replacement",
      "Description" => "owned-spec",
      "ControlGroup" => receipt["control_group"]
    }

    refute Systemd.matching_incarnation?(receipt, current)
    refute Systemd.matching_incarnation?(%{}, %{})
    assert Systemd.matching_incarnation?(receipt, %{current | "InvocationID" => "original"})
  end

  test "populated cgroup evidence cannot be confused with an exited main process" do
    refute Systemd.empty_events?("populated 1\nfrozen 0\n")
    assert Systemd.empty_events?("populated 0\nfrozen 0\n")
    refute Systemd.empty_events?("populated 0\npopulated 1\n")
    refute Systemd.empty_events?("frozen 0\n")
  end

  test "inactive state cannot prove absence while a start job is pending or job evidence is missing" do
    idle = %{"LoadState" => "loaded", "ActiveState" => "inactive", "Job" => "0"}
    assert Systemd.quiescent_unit?(idle)
    assert Systemd.quiescent_unit?(%{"LoadState" => "not-found", "Job" => "0"})
    refute Systemd.quiescent_unit?(%{idle | "Job" => "42"})
    assert Systemd.quiescent_unit?(%{idle | "Job" => ""})
    refute Systemd.quiescent_unit?(Map.delete(idle, "Job"))
    refute Systemd.quiescent_unit?(%{idle | "ActiveState" => "activating"})
    refute Systemd.quiescent_unit?(%{"LoadState" => "not-found", "Job" => "42"})
  end

  test "controller properties are parsed without constructing atoms" do
    assert {:ok, %{"InvocationID" => "abc", "ActiveState" => "active"}} =
             Systemd.parse_properties("InvocationID=abc\nActiveState=active\n")

    assert {:error, _} = Systemd.parse_properties("ActiveState=active\nActiveState=inactive\n")
  end

  test "cold-start records reject compressed or unexpected data before adoption" do
    assert {:error, _} = Systemd.decode_record(:erlang.term_to_binary(%{"not_an_intent" => 1}))
    assert {:error, _} = Systemd.decode_record(<<131, 80, 255, 255, 255, 255, 0>>)
  end
end
