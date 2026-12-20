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

  def start_link({%Deployment{shape: :local}, _}), do: Error.deferred("embedded_executor")
  def start_link({%Deployment{shape: :one_shot}, _}), do: Error.deferred("cli_executor")
  def start_link({%Deployment{custody: :port_owner}, _}), do: Error.deferred("otp_port")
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

  def pin(%Deployment{shape: :endpoint} = plan, endpoint) do
    target = %Target{authority_id: plan.authority, selector: {:worker, plan.id}}
    with {:ok, options} <- Direct.pin(target, endpoint), do: {:ok, target, options}
  end
  def pin(%Deployment{shape: shape}, _), do: Error.deferred("executor.#{shape}")
end
