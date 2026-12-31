defmodule Snakepit.Worker.Instance do
  @moduledoc """
  One independently supervised deployment. The returned PID identifies this
  instance only. Store no default worker. A restarted instance needs a fresh pin.
  """
  alias Snakepit.Core.{Deployment, Error, Target}
  alias Snakepit.Worker.{Direct, Endpoint, Transport}

  def child_spec({%Deployment{} = plan, opts}) do
    %{
      id: {__MODULE__, plan.authority, plan.id},
      start: {__MODULE__, :start_link, [{plan, opts}]},
      restart: :temporary
    }
  end

  def start_link({%Deployment{shape: :endpoint, driver: :binding} = plan, opts}) do
    with {:ok, endpoint} <- endpoint_options(plan, opts), do: Endpoint.start_link(endpoint)
  end

  def start_link({%Deployment{shape: :endpoint, driver: :owner} = plan, opts}) do
    adapter = Keyword.get(opts, :owner)

    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :start_link, 2),
      do: adapter.start_link(plan, opts),
      else: {:error, Error.new(:invalid_custody)}
  end

  def endpoint_options(plan, opts) do
    with {:ok, base} <- Transport.endpoint(plan.id, plan.transport, opts) do
      {:ok, Keyword.merge(base, authority_id: plan.authority, ownership: :attached)}
    end
  end

  def pin(plan, pid, opts \\ [])

  def pin(%Deployment{shape: :endpoint, driver: :owner} = plan, pid, opts) do
    owner = Keyword.get(opts, :owner)
    pin_endpoint(plan, owner.endpoint(pid))
  catch
    :exit, _ -> {:error, Error.new(:target_unavailable)}
  end

  def pin(%Deployment{shape: :endpoint, driver: :binding} = plan, endpoint, _) do
    with :ok <- Endpoint.await_ready(endpoint), do: pin_endpoint(plan, endpoint)
  end
  def pin(%Deployment{shape: :endpoint} = plan, endpoint, _), do: pin_endpoint(plan, endpoint)

  @doc false
  def discard_retired(%Deployment{driver: :binding}, supervisor, endpoint) do
    status = Endpoint.status(endpoint)
    pending = Enum.any?(status.retained_callbacks, fn {_, value} -> value not in [false, 0] end)
    if not pending and status.unresolved_cleanup_count == 0,
      do: DynamicSupervisor.terminate_child(supervisor, endpoint), else: :retained
  catch :exit, _ -> :retained end
  def discard_retired(_, _, _), do: :retained

  defp pin_endpoint(plan, endpoint) do
    target = %Target{authority_id: plan.authority, selector: {:worker, plan.id}}
    with {:ok, options} <- Direct.pin(target, endpoint), do: {:ok, target, options}
  end
end
