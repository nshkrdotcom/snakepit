defmodule Snakepit.Core.ExecutionProfile do
  @moduledoc """
  Design-only boundary for optional lifecycles. Share Invocation.ref, requirements,
  authority and causal evidence; do not force stream or job lifetimes into invoke/3.
  A reservation is current capacity, not compatibility or permission. These shapes
  authorize nothing and do not advertise an implemented scheduler or lifecycle.
  """
  defmodule ExecutionLane do
    @moduledoc "Host-local policy for a single owner. No automatic runtime selection."
    @enforce_keys [
      :owner,
      :domain,
      :affinity,
      :scheduler,
      :max_in_flight,
      :max_pending_bytes,
      :native_threads,
      :reentrancy,
      :on_cancel
    ]
    defstruct @enforce_keys
    # Defaults for an external Direct worker are one active call, no waiting
    # callers and no nested entry. Blocking work needs a separate owning lane.
  end

  defmodule Reservation do
    @moduledoc "Capacity reserved for a worker."
    @enforce_keys [
      :authority,
      :deployment_id,
      :request_id,
      :attempt_id,
      :capacity_id,
      :limits,
      :release_condition
    ]
    defstruct @enforce_keys
  end

  defmodule DurableIntent do
    @moduledoc "Durable execution requirements for a request."
    @enforce_keys [
      :principal,
      :operation,
      :requirements,
      :submission_key,
      :policy_id,
      :approval_at,
      :trace,
      :request_id,
      :release_id
    ]
    defstruct @enforce_keys
    # approval_at is an explicit submission/dispatch/both policy; durable grants
    # are not serialized live host Grant structs. Revalidation and revocation
    # behavior remain required design obligations for a real durable backend.
  end

  defmodule StreamIntent do
    @moduledoc "Stream delivery requirements for a request."
    @enforce_keys [
      :principal,
      :operation,
      :requirements,
      :credit,
      :loss_policy,
      :trace,
      :request_id,
      :stream_id,
      :authority,
      :revocation
    ]
    defstruct @enforce_keys
  end
end
