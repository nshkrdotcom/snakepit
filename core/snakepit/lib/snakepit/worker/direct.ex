defmodule Snakepit.Worker.Direct do
  @moduledoc """
  Core executor for one local Endpoint PID. No pool or name resolution.
  Pin once after authentication. A replacement endpoint needs a new context.
  Process custody, binding selection and deployment approval belong to the host.
  """
  @behaviour Snakepit.Core.Executor
  alias Snakepit.Core.{Error, Outcome, Request, Requirements, Target}
  alias Snakepit.Worker.Endpoint

  def pin(%Target{node: :local, authority_id: authority, selector: {:worker, id}} = target, pid)
      when is_pid(pid) and node(pid) == node() do
    with :ok <- Target.validate(target),
         {:ok, %{authority_id: ^authority, worker_id: ^id, readiness: :workload_ready} = facts} <-
           Endpoint.describe(pid) do
      {:ok,
       [executor: __MODULE__, executor_options: [route: {target, pid, Requirements.fence(facts)}]]}
    else
      _ -> {:error, Error.new(:target_unavailable)}
    end
  catch
    :exit, _ -> {:error, Error.new(:target_unavailable)}
  end

  def pin(_, _), do: {:error, Error.new(:invalid_target)}

  @impl true
  def invoke(target, request, opts) do
    case route(target, request.requirements, opts) do
      {:ok, pid, requirements} ->
        Endpoint.invoke(pid, %{request | requirements: requirements}, opts)

      {:error, error} ->
        Outcome.rejected(request, error)
    end
  end

  @impl true
  def open_scope(target, owner, opts) do
    with {:ok, pid, requirements} <- route(target, opts[:requirements], opts) do
      Endpoint.open_scope(pid, owner, Keyword.put(opts, :requirements, requirements))
    end
  end

  # Cleanup follows the original resource identity even if placement
  # requirements later change. Endpoint authorizes the scope and caller.
  @impl true
  def close_scope(target, scope, opts) do
    cleanup(target, :close_scope, scope, opts, &Endpoint.close_scope(&1, scope, opts))
  end

  @impl true
  def release(target, scope, handles, opts) do
    cleanup(target, :release, scope, opts, &Endpoint.release(&1, scope, handles, opts))
  end

  defp cleanup(target, action, scope, opts, run) do
    case route(target, nil, opts) do
      {:ok, pid, _} ->
        run.(pid)

      {:error, error} ->
        request = Request.resource(Atom.to_string(action), scope, %{}, opts)
        Outcome.rejected(request, error)
    end
  end

  defp route(target, requirements, opts) do
    case Keyword.fetch(opts, :route) do
      {:ok, {^target, pid, fence}} when is_pid(pid) and node(pid) == node() ->
        with true <- Process.alive?(pid),
             {:ok, pinned} <- Requirements.with_approved_fences(requirements, [fence]) do
          {:ok, pid, pinned}
        else
          false -> {:error, Error.new(:stale_target)}
          error -> error
        end

      _ ->
        {:error, Error.new(:invalid_target)}
    end
  end
end
