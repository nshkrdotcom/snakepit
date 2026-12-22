defmodule Snakepit.Core.Eligibility do
  @moduledoc "Derived endpoint facts, never a reservation. Structural subscriptions omit busy flicker."
  defstruct [
    :authority_id,
    :authority_epoch,
    :worker_id,
    :incarnation_id,
    :session_id,
    :profile,
    :catalog_id,
    :reason,
    max_in_flight: 1,
    lane_limits: %{},
    observed_seq: 0,
    lifecycle_phase: :attached,
    transport_state: :disconnected,
    readiness: :unready,
    admission: :unavailable,
    capabilities: %{},
    labels: %{},
    resource_facts: %{},
    environment_claims: %{},
    cleanup_status: :clean,
    unresolved_cleanup_count: 0
  ]

  @type t :: %__MODULE__{}
  def selectable?(%__MODULE__{readiness: :workload_ready, admission: admission}),
    do: admission in [:available, :busy]

  def selectable?(_), do: false
end
