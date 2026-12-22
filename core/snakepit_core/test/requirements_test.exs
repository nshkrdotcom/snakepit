defmodule Snakepit.Core.RequirementsTest do
  use ExUnit.Case, async: true
  alias Snakepit.Core.{Eligibility, Requirements}

  test "requirements and approved fences are conjunctions, not capacity claims" do
    facts = %Eligibility{
      authority_id: "a",
      authority_epoch: "epoch",
      worker_id: "w",
      incarnation_id: "i",
      session_id: "session",
      readiness: :workload_ready,
      admission: :busy,
      labels: %{"device" => "gpu"}
    }

    assert Eligibility.selectable?(facts)
    requirement = %Requirements{labels: %{"device" => "gpu"}}

    assert {:ok, fenced} =
             Requirements.with_approved_fences(requirement, [Requirements.fence(facts)])

    assert :ok = Requirements.satisfied?(fenced, facts)
    assert {:error, _} = Requirements.satisfied?(fenced, %{facts | session_id: "replacement"})
    assert {:error, _} = Requirements.satisfied?(fenced, %{facts | labels: %{"device" => "cpu"}})
    assert {:ok, impossible} = Requirements.with_approved_fences(fenced, [])
    assert {:error, _} = Requirements.satisfied?(impossible, facts)
  end
end
