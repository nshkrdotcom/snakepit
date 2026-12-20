defmodule Snakepit.Worker.Instance do
  @moduledoc """
  One independently supervised deployment. The returned PID identifies this
  instance only. Store no default worker. A restarted instance needs a fresh pin.
  """
  alias Snakepit.Core.{Deployment, Error, Target}
  alias Snakepit.Worker.{Direct, Endpoint}

  def child_spec({%Deployment{} = plan, opts}) do
    %{id: {__MODULE__, plan.authority, plan.id},
      start: {__MODULE__, :start_link, [{plan, opts}]}, restart: :temporary}
  end

  def start_link({%Deployment{shape: :endpoint, custody: :port_owner} = plan, opts}) do
    # An explicit Port binding owns its port in the connecting endpoint.
    # It cannot claim Sub containment or durable recovery.
    with {:ok, endpoint} <- endpoint_options(plan, opts), do: Endpoint.start_link(endpoint)
  end
  def start_link({%Deployment{shape: :endpoint, custody: :attached} = plan, opts}) do
    with {:ok, endpoint} <- endpoint_options(plan, opts), do: Endpoint.start_link(endpoint)
  end

  def start_link({%Deployment{shape: :endpoint, custody: custody} = plan, opts})
      when custody in [:sub_direct, :sub_independent] do
    adapter = Keyword.get(opts, :owner, Snakepit.Sub.Owner)
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :start_link, 2),
      do: apply(adapter, :start_link, [plan, opts]),
      else: Error.deferred("sub_owner")
  end

  def endpoint_options(plan, opts) do
    with {:ok, base} <- Snakepit.Worker.Transport.endpoint(plan.id, plan.transport, opts) do
      {:ok, Keyword.merge(base, authority_id: plan.authority, ownership: :attached)}
    end
  end

  def pin(plan, pid, opts \\ [])
  def pin(%Deployment{shape: :endpoint, custody: custody} = plan, pid, opts)
      when custody in [:sub_direct, :sub_independent] do
    owner = Keyword.get(opts, :owner, Snakepit.Sub.Owner)
    pin_endpoint(plan, owner.endpoint(pid))
  catch
    :exit, _ -> {:error, Error.new(:target_unavailable)}
  end
  def pin(%Deployment{shape: :endpoint} = plan, endpoint, _), do: pin_endpoint(plan, endpoint)
  defp pin_endpoint(plan, endpoint) do
    target = %Target{authority_id: plan.authority, selector: {:worker, plan.id}}
    with {:ok, options} <- Direct.pin(target, endpoint), do: {:ok, target, options}
  end
end
