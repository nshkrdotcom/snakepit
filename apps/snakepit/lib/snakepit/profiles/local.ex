defmodule Snakepit.Profiles.LocalOwned.LaunchIntent do
  @moduledoc """
  Immutable intent persisted before creating the guest service. Host service and
  host invocation identify its parent. Endpoint identity records the intended
  endpoint, while the configuration digest identifies the selected launch settings.
  Credentials are never part of the intent.
  """
  @enforce_keys [
    :run_id,
    :launch_id,
    :route,
    :host_boot_id,
    :host_service,
    :host_invocation_id,
    :unit_name,
    :endpoint_identity,
    :configuration_digest
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          run_id: binary(),
          launch_id: binary(),
          route: Snakepit.Contract.Route.t(),
          host_boot_id: binary(),
          host_service: binary(),
          host_invocation_id: binary(),
          unit_name: binary(),
          endpoint_identity: binary(),
          configuration_digest: binary()
        }
end

defmodule Snakepit.Profiles.LocalOwned.LaunchReceipt do
  @moduledoc "Linux service-manager identity for one verified incarnation, never a PID-only receipt."
  @enforce_keys [:intent, :invocation_id, :cgroup_identity]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          intent: Snakepit.Profiles.LocalOwned.LaunchIntent.t(),
          invocation_id: binary(),
          cgroup_identity: binary()
        }
end

defmodule Snakepit.Lifecycle do
  @moduledoc "Provision and reclaim a guest container. A successful reclaim proves the original resource absent."
  @type reservation :: term()
  @type external_receipt :: term()
  @callback reserve(map()) :: {:ok, reservation()} | {:error, Snakepit.Contract.Error.t()}
  @callback launch(reservation()) ::
              {:ok, external_receipt()} | {:error, Snakepit.Contract.Error.t()}
  @callback reclaim(reservation() | external_receipt()) ::
              {:ok, :gone} | {:error, Snakepit.Contract.Error.t()}
end

defmodule Snakepit.Channel do
  @moduledoc "A communication binding translates the native contract without interpreting the guest dialect."
  @callback connect(map()) :: {:ok, term()} | {:error, Snakepit.Contract.Error.t()}
  @callback dispatch(term(), Snakepit.Contract.Route.t(), binary(), Snakepit.Contract.Request.t()) ::
              :ok | {:error, Snakepit.Contract.Error.t()}
  @callback close(term()) :: :ok | {:error, Snakepit.Contract.Error.t()}
end

defmodule Snakepit.Profiles.LocalOwned do
  @moduledoc """
  Target Linux service-manager profile. One transient service per launch,
  uniquely identified by boot id, unit name and InvocationID. Require cgroup v2,
  KillMode=control-group, no delegation/migration and a host-owned BEAM service
  dependency. Durable intent precedes StartTransientUnit. Reclamation requires
  verified absence of that original contained workload. The skeleton performs
  no launch, scanning or signaling.
  """
  @behaviour Snakepit.Lifecycle
  alias Snakepit.Contract.Error
  @impl true
  def reserve(_spec), do: {:error, Error.new(:not_implemented)}
  @impl true
  def launch(_reservation), do: {:error, Error.new(:not_implemented)}
  @impl true
  def reclaim(_reservation), do: {:error, Error.new(:not_implemented)}
end

defmodule Snakepit.Profiles.GRPC do
  @moduledoc "First transport target. Disabled until authenticated, versioned channel conformance passes."
  @behaviour Snakepit.Channel
  alias Snakepit.Contract.Error
  @impl true
  def connect(_profile), do: {:error, Error.new(:not_implemented)}
  @impl true
  def dispatch(_channel, _route, _attempt, _request), do: {:error, Error.new(:not_implemented)}
  @impl true
  def close(_channel), do: {:error, Error.new(:not_implemented)}
end

defmodule Snakepit.Runtime.Worker do
  @moduledoc """
  A single guest incarnation is a temporary child of the cohort's dynamic
  supervisor. Only the pool may request a replacement after verified retirement.
  Its first profile stays closed before any child or external process is created.
  """
  def child_spec(spec) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [spec]},
      restart: :temporary,
      type: :worker
    }
  end

  def start_link(_spec), do: {:error, Snakepit.Contract.Error.new(:not_implemented)}
end
