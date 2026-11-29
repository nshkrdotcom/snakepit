defmodule Snakepit.Executor do
  @moduledoc """
  Local authority resolver for the initial composition. Registry addresses and PIDs stop here.
  `node: :local` is the only placement implemented; a future executor can route the same Core data.
  Dispatch loss is conservatively unknown. Lookup absence is provably rejected.
  """
  @behaviour Snakepit.Core.Executor
  alias Snakepit.Core.{Error, Operation, Outcome, Request, Target}

  @impl true
  def invoke(target, request, opts \\ []) do
    with :ok <- Request.validate(request), {:ok, pid, adapter} <- resolve(target) do
      opts = Keyword.put_new(opts, :caller, self())
      try do
        adapter.invoke(pid, request, opts)
      catch
        :exit, _ -> Outcome.unknown(request, :authority_lost)
      end
    else
      {:error, error} -> Outcome.rejected(request, error)
    end
  end

  @impl true
  def open_scope(target, owner_id, opts) do
    request = control_request(:open_scope, nil, opts)
    opts = control_options(request, opts)
    with {:ok, pid, adapter} <- resolve(target) do
      try do
        adapter.open_scope(pid, owner_id, opts)
      catch
        :exit, _ -> {:error, Error.new(:scope_open_unknown, "scope authority was lost after submission", %{
          "request_id" => request.request_id, "attempt_id" => request.attempt_id,
          "trace_id" => request.trace.trace_id})}
      end
    end
  end

  @impl true
  def close_scope(target, scope, opts), do: resource(target, :close_scope, [scope], scope, opts)
  @impl true
  def release(target, scope, handles, opts), do: resource(target, :release, [scope, handles], scope, opts)

  defp resource(target, action, args, scope, opts) do
    request = control_request(action, scope, opts)
    opts = control_options(request, opts)
    with {:ok, pid, adapter} <- resolve(target) do
      try do
        apply(adapter, action, [pid | args] ++ [opts])
      catch
        :exit, _ -> Outcome.unknown(request, :authority_lost)
      end
    else
      {:error, error} -> Outcome.rejected(request, error)
    end
  end

  defp control_request(action, scope, opts) do
    %Request{request_id: Keyword.get_lazy(opts, :request_id, &id/0),
      attempt_id: Keyword.get_lazy(opts, :attempt_id, &id/0),
      trace: Keyword.get_lazy(opts, :trace, fn -> Snakepit.trace() end),
      budget_ms: Keyword.get(opts, :budget_ms, 5_000), scope: scope,
      operation: %Operation{namespace: "snakepit.resource", name: Atom.to_string(action), payload: %{}}}
  end

  defp control_options(request, opts) do
    opts |> Keyword.put_new(:caller, self()) |> Keyword.put(:request_id, request.request_id)
      |> Keyword.put(:attempt_id, request.attempt_id) |> Keyword.put(:trace, request.trace)
  end

  def resolve(%Target{node: node}) when node != :local,
    do: {:error, Error.new(:unsupported_placement, "this composition owns only node: :local")}
  def resolve(%Target{authority_id: authority, selector: {kind, id}} = target) do
    with :ok <- Target.validate(target) do
      try do
        case Registry.lookup(Snakepit.Registry, {authority, kind, id}) do
          [{pid, adapter}] when is_atom(adapter) -> {:ok, pid, adapter}
          [] -> {:error, Error.new(:target_unavailable, "target is not registered")}
        end
      rescue
        ArgumentError -> {:error, Error.new(:authority_unavailable, "Snakepit.Runtime is not started")}
      end
    end
  end
  def resolve(_), do: {:error, Error.new(:invalid_target)}
  defp id, do: :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
end
