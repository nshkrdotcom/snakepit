defmodule Snakepit do
  @moduledoc """
  Initial single-Elixir-authority composition. Targets are portable data; the local executor
  resolves them. A local authority may manage a guest on any authenticated network endpoint.
  Add `Snakepit.Runtime` to your supervision tree explicitly; application loading starts no workers.
  """
  alias Snakepit.Core.{Target, Trace}

  @doc "Portable target for an explicitly supplied operation executor."
  def backend(id, opts \\ []), do: target({:backend, id}, opts)
  def worker(id, opts \\ []), do: target({:worker, id}, opts)
  def pool(id, opts \\ []), do: target({:pool, id}, opts)
  def target(selector, opts \\ []) do
    target = %Target{authority_id: Keyword.get(opts, :authority_id, "snakepit"),
      selector: selector, node: Keyword.get(opts, :node, :local)}
    case Target.validate(target) do
      :ok -> target
      {:error, error} -> raise ArgumentError, error.message
    end
  end

  @doc "Build a worker entry for Runtime using the same transport selection as Lite."
  def transport(id, route, opts), do: Snakepit.Worker.Transport.endpoint(id, route, opts)

  def trace(opts \\ []) do
    %Trace{trace_id: Keyword.get_lazy(opts, :trace_id, fn -> id(16) end),
      span_id: Keyword.get_lazy(opts, :span_id, fn -> id(8) end),
      parent_span_id: Keyword.get(opts, :parent_span_id), metadata: Keyword.get(opts, :metadata, %{})}
  end
  defp id(bytes), do: :crypto.strong_rand_bytes(bytes) |> Base.encode16(case: :lower)

  @doc "Start a previously unavailable configured worker; no invocation is replayed."
  def start_worker(id, opts \\ []), do: Supervisor.restart_child(children(opts), {:worker, id})

  @doc "Explicitly restart one worker authority (and its custody pair if owned), fencing old scopes."
  def restart_worker(id, opts \\ []) do
    case Supervisor.terminate_child(children(opts), {:worker, id}) do
      :ok -> start_worker(id, opts)
      error -> error
    end
  end

  @doc "Inspect a registered service or its bounded startup error. No credentials are returned."
  def status(target, opts \\ [])
  def status(%Snakepit.Jobs{} = store, id), do: Snakepit.Jobs.status(store, id)
  def status(%Target{authority_id: authority, selector: {kind, id}} = target, opts) do
    case Snakepit.Executor.resolve(target, opts) do
      {:ok, pid, adapter} ->
        try do
          if function_exported?(adapter, :status, 1), do: adapter.status(pid),
            else: %{eligibility: :unknown, error: Snakepit.Core.Error.new(:status_unsupported)}
        catch
          :exit, _ -> %{eligibility: :unavailable, error: Snakepit.Core.Error.new(:authority_lost)}
        end
      {:error, %{code: :target_unavailable} = error} ->
        try do
          unavailable = case Registry.meta(Snakepit.Executor.registry(opts), {:start_error, {authority, kind, id}}) do
            {:ok, start_error} -> %{eligibility: :unavailable, error: start_error}
            :error -> %{eligibility: :unavailable, error: error}
          end
          case {kind, Registry.lookup(Snakepit.Executor.registry(opts), {authority, :custodian, id})} do
            {:worker, [{pid, Snakepit.Worker.Lifecycle}]} ->
              # Raw provider/start exceptions may contain credentials or unbounded terms.
              custody = Snakepit.Worker.Lifecycle.status(pid)
              Map.put(unavailable, :custody, Map.take(custody, [:phase, :capacity_owned, :identity]))
            _ -> unavailable
          end
        rescue
          ArgumentError -> %{eligibility: :unavailable, error: error}
        catch
          :exit, _ -> %{eligibility: :unavailable, error: error}
        end
      {:error, error} -> %{eligibility: :unavailable, error: error}
    end
  end

  def describe(target, opts \\ []), do: Snakepit.Executor.describe(target, opts)
  def drain_worker(target, opts \\ []) do
    with {:ok, pid, Snakepit.Worker.Endpoint} <- Snakepit.Executor.resolve(target, opts),
      do: Snakepit.Worker.Endpoint.drain(pid, opts)
  end
  defp children(opts), do: {:via, Registry, {Snakepit.Executor.registry(opts), :runtime_children}}

  defdelegate submit(store, key, release_id, operation, budget_ms), to: Snakepit.Jobs
  defdelegate submit(store, key, release_id, operation, budget_ms, trace), to: Snakepit.Jobs
  defdelegate result(store, job_id), to: Snakepit.Jobs
  defdelegate cancel(store, job_id), to: Snakepit.Jobs

  defdelegate invoke(target, request), to: Snakepit.Executor
  defdelegate invoke(target, request, opts), to: Snakepit.Executor
  defdelegate open_scope(target, owner_id, opts), to: Snakepit.Executor
  defdelegate close_scope(target, scope, opts), to: Snakepit.Executor
  defdelegate release(target, scope, handles, opts), to: Snakepit.Executor
end
