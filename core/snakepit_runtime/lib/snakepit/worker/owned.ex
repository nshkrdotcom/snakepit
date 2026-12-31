defmodule Snakepit.Worker.Owned do
  @moduledoc """
  One owned endpoint's supervision boundary, independent of all pools.

  Custodian and endpoint restart together. The provider's durable record lives
  outside this pair; Lifecycle proves a recovered workload gone before a new
  launch. A stable `custodian_name` prevents stale PID ownership after restart.
  Endpoint names and custodian names may use the host's existing Registry.

  Initial endpoint failure leaves the custodian and this supervisor alive while
  reclamation runs. A started Endpoint retains its unavailable control owner, and
  neither successful cleanup nor an uncertain launch triggers a replacement.
  The host explicitly restarts the whole pair after proof permits it.

  Before starting a host cohort, call the configured provider's `reconcile/1`.
  Snakepit.Runtime performs that cold-start barrier. A standalone host must do
  the same; per-intent startup alone cannot find workers removed from config.
  """
  use Supervisor
  alias Snakepit.Worker.{Endpoint, Lifecycle}

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  def child_spec(opts) do
    endpoint = Keyword.fetch!(opts, :endpoint)

    %{
      id: {__MODULE__, Keyword.fetch!(endpoint, :id)},
      type: :supervisor,
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  @impl true
  def init(opts) do
    custodian_name = Keyword.fetch!(opts, :custodian_name)

    lifecycle = [
      name: custodian_name,
      provider: Keyword.fetch!(opts, :provider),
      intent: Keyword.fetch!(opts, :intent),
      provider_options: Keyword.get(opts, :provider_options, []),
      start_timeout: Keyword.get(opts, :start_timeout, 60_000),
      shutdown_timeout_ms: Keyword.get(opts, :shutdown_timeout_ms, 10_000),
      telemetry_sink: Keyword.get(Keyword.fetch!(opts, :endpoint), :telemetry_sink)
    ]

    endpoint =
      opts |> Keyword.fetch!(:endpoint) |> Keyword.put(:ownership, {:owned, custodian_name})

    children = [
      Supervisor.child_spec({Lifecycle, lifecycle}, id: :lifecycle),
      Supervisor.child_spec({Endpoint, endpoint},
        id: :endpoint,
        start: {Snakepit.Worker.Owned.EndpointStart, :start_link, [endpoint, custodian_name]}
      )
    ]

    Supervisor.init(children,
      strategy: :one_for_all,
      max_restarts: Keyword.get(opts, :max_restarts, 3),
      max_seconds: Keyword.get(opts, :max_seconds, 5)
    )
  end
end

defmodule Snakepit.Worker.Owned.EndpointStart do
  @moduledoc false
  alias Snakepit.Worker.{Endpoint, Lifecycle}

  # This adapter handles configuration failure before an Endpoint owner exists.
  # Its asynchronous binding startup keeps that owner alive on failure. A started Endpoint is
  # still the supervised permanent child, so operational failures restart the
  # one_for_all pair and pass through the provider's recovery barrier.
  def start_link(options, custodian) do
    case Lifecycle.status(custodian) do
      %{phase: :running} ->
        case Endpoint.start_link(options) do
          {:ok, _} = started -> started
          failure -> unavailable(custodian, failure)
        end

      _ ->
        :ignore
    end
  rescue
    _ -> unavailable(custodian, :endpoint_start_failed)
  catch
    _, _ -> unavailable(custodian, :endpoint_start_failed)
  end

  defp unavailable(custodian, failure) do
    Lifecycle.retire(custodian, {:endpoint_start_failed, failure})
    :ignore
  end
end
