defmodule Snakepit.Worker.SessionEndpoint do
  @moduledoc """
  Multiplexed authority skeleton. Connect, authenticate, negotiate and warm
  under separate deadlines before publishing capacity. A retired epoch cannot
  complete an exchange. Quiescence or proven isolation releases the lane.
  """
  @behaviour Snakepit.Core.Session.Service
  alias Snakepit.Core.Error

  defstruct [
    :selection,
    :fence,
    :catalog,
    :policy_revision,
    phase: :connecting,
    in_flight: %{},
    pending_decisions: %{},
    lane_usage: %{},
    deliveries: %{},
    control_bytes: 0,
    data_bytes: 0
  ]

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  def start_link(_opts), do: Error.deferred("session.endpoint")
  @impl true
  def submit(_endpoint, _request, _owner, _reply_to), do: Error.deferred("session.submit")
  @impl true
  def control(_endpoint, _command, _sender), do: Error.deferred("session.control")
end

defmodule Snakepit.Worker.ClientRoute do
  @moduledoc """
  Supervised per-client route, independent of Pool and Registry. Resolve and
  pin once per fresh stateless attempt after authenticated readiness. Preserve
  authority, release, catalog and custody constraints on replacement. No replay,
  rebinding of resources, or automatic fallback to a different session profile.
  """
  alias Snakepit.Core.Error
  alias Snakepit.Worker.Transport

  defstruct [
    :target,
    :release_id,
    :catalog_id,
    :continuity,
    :session_profile,
    :incarnation,
    :owner,
    phase: :starting
  ]

  def connect(supervisor, plan, opts) do
    case Keyword.get(opts, :session_profile, :serial) do
      :multiplex ->
        with {:ok, config} <- Transport.session(plan.id, plan.transport, opts),
             do: start_route(supervisor, plan, config, Snakepit.Worker.SessionEndpoint)

      :serial ->
        start_route(supervisor, plan, opts, Snakepit.Worker.Endpoint)
    end
  end

  defp start_route(_supervisor, _plan, _config, _endpoint),
    do: Error.deferred("worker.client_route")

  def await_ready(_route, _timeout_ms), do: Error.deferred("worker.readiness")
end
