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

  def start_link({%Deployment{shape: shape} = plan, opts}) when shape in [:local, :one_shot] do
    with {:ok, backend} <- backend(plan, opts), do: backend.start_link(plan, opts)
  end

  def start_link({%Deployment{custody: :port_owner} = plan, opts}) do
    # An explicit Port binding owns its port in the connecting endpoint.
    # It cannot claim Sub containment or durable recovery.
    with {:ok, endpoint} <- endpoint_options(plan, opts), do: Endpoint.start_link(endpoint)
  end
  def start_link({%Deployment{custody: :attached} = plan, opts}) do
    with {:ok, endpoint} <- endpoint_options(plan, opts), do: Endpoint.start_link(endpoint)
  end

  def start_link({%Deployment{custody: custody} = plan, opts})
      when custody in [:sub_direct, :sub_independent] do
    adapter = Keyword.get(opts, :owner, Snakepit.Sub.Owner)
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :start_link, 2),
      do: apply(adapter, :start_link, [plan, opts]),
      else: Error.deferred("sub_owner")
  end

  def endpoint_options(plan, opts) do
    binding = Keyword.get(opts, :binding, default_binding(plan.transport))
    cond do
      is_nil(binding) or not Code.ensure_loaded?(binding) ->
        Error.deferred("binding.#{plan.transport}")
      not function_exported?(binding, :connect, 1) or not function_exported?(binding, :execute, 2) ->
        {:error, Error.new(:invalid_binding)}
      true ->
        {:ok, [id: plan.id, authority_id: plan.authority, binding: binding,
               binding_options: Keyword.get(opts, :binding_options, []), ownership: :attached]}
    end
  end

  defp default_binding(:grpc), do: Snakepit.GRPC.Binding
  defp default_binding(_), do: nil

  def pin(plan, pid, opts \\ [])
  def pin(%Deployment{shape: :endpoint, custody: custody} = plan, pid, opts)
      when custody in [:sub_direct, :sub_independent] do
    owner = Keyword.get(opts, :owner, Snakepit.Sub.Owner)
    pin_endpoint(plan, owner.endpoint(pid))
  catch
    :exit, _ -> {:error, Error.new(:target_unavailable)}
  end
  def pin(%Deployment{shape: :endpoint} = plan, endpoint, _), do: pin_endpoint(plan, endpoint)
  def pin(plan, pid, opts) do
    with {:ok, backend} <- backend(plan, opts), do: backend.pin(plan, pid)
  end

  defp backend(plan, opts) do
    default = if plan.shape == :one_shot, do: Snakepit.Sub.CLI
    module = Keyword.get(opts, :backend, default)
    if is_atom(module) and not is_nil(module) and Code.ensure_loaded?(module) and
         function_exported?(module, :start_link, 2) and function_exported?(module, :pin, 2),
      do: {:ok, module},
      else: Error.deferred("executor.#{plan.transport}")
  end

  defp pin_endpoint(plan, endpoint) do
    target = %Target{authority_id: plan.authority, selector: {:worker, plan.id}}
    with {:ok, options} <- Direct.pin(target, endpoint), do: {:ok, target, options}
  end
end
