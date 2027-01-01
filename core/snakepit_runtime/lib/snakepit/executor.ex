defmodule Snakepit.Executor do
  @moduledoc """
  Local authority resolver for the initial composition. Registry addresses and PIDs stop here.
  `node: :local` is the only placement implemented; a future executor can route the same Core data.
  Dispatch loss is conservatively unknown. Lookup absence is provably rejected.
  """
  @behaviour Snakepit.Core.Executor
  alias Snakepit.Core.{Error, Outcome, Request, Target}

  @doc "Submit one attempt to the registered authority."
  @impl true
  def invoke(target, request, opts \\ []) do
    with :ok <- Request.ingress(request), {:ok, pid, adapter} <- resolve(target, opts) do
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

  @doc "Open a resource scope for the original owner."
  @impl true
  def open_scope(target, owner_id, opts) do
    request = control_request(:open_scope, nil, opts)
    opts = control_options(request, opts)

    with {:ok, pid, adapter} <- resolve(target, opts) do
      try do
        adapter.open_scope(pid, owner_id, opts)
      catch
        :exit, _ ->
          {:error,
           Error.new(:scope_open_unknown, "scope authority was lost after submission", %{
             "request_id" => request.request_id,
             "attempt_id" => request.attempt_id,
             "trace_id" => request.trace.trace_id
           })}
      end
    end
  end

  @doc "Close the scope at its owning endpoint."
  @impl true
  def close_scope(target, scope, opts), do: resource(target, :close_scope, [scope], scope, opts)
  @doc "Release handles through the scope authority."
  @impl true
  def release(target, scope, handles, opts),
    do: resource(target, :release, [scope, handles], scope, opts)

  defp resource(target, action, args, scope, opts) do
    request = control_request(action, scope, opts)
    opts = control_options(request, opts)

    case resolve(target, opts) do
      {:ok, pid, adapter} ->
        try do
          apply(adapter, action, [pid | args] ++ [opts])
        catch
          :exit, _ -> Outcome.unknown(request, :authority_lost)
        end

      {:error, error} ->
        Outcome.rejected(request, error)
    end
  end

  defp control_request(action, scope, opts),
    do: Request.resource(Atom.to_string(action), scope, %{}, resource_ids(opts))

  defp control_options(request, opts) do
    opts
    |> Keyword.put_new(:caller, self())
    |> Keyword.put(:request_id, request.request_id)
    |> Keyword.put(:attempt_id, request.attempt_id)
    |> Keyword.put(:trace, request.trace)
  end

  def resolve(target, opts \\ [])

  def resolve(%Target{node: node}, _opts) when node != :local,
    do: {:error, Error.new(:unsupported_placement, "this composition owns only node: :local")}

  def resolve(%Target{authority_id: authority, selector: {kind, id}} = target, opts) do
    with :ok <- Target.validate(target), :ok <- local_authority(target, opts) do
      try do
        case Registry.lookup(registry(opts), {authority, kind, id}) do
          [{pid, adapter}] when is_atom(adapter) -> {:ok, pid, adapter}
          [] -> {:error, Error.new(:target_unavailable, "target is not registered")}
        end
      rescue
        ArgumentError ->
          {:error, Error.new(:authority_unavailable, "Snakepit.Runtime is not started")}
      end
    end
  end

  def resolve(_, _), do: {:error, Error.new(:invalid_target)}
  def registry(opts), do: Keyword.get(opts, :runtime, Snakepit.Runtime.ref()).registry

  defp local_authority(target, opts) do
    case Keyword.get(opts, :runtime) do
      nil -> :ok
      %Snakepit.Runtime.Ref{authority_id: authority} when authority == target.authority_id -> :ok
      _ -> {:error, Error.new(:authority_unavailable)}
    end
  end

  @impl true
  def describe(target, opts), do: observe(target, opts, :describe, [])
  @impl true
  def subscribe(target, pid, opts), do: observe(target, opts, :subscribe, [pid])
  @impl true
  def unsubscribe(target, token, opts), do: observe(target, opts, :unsubscribe, [token])

  defp observe(target, opts, method, args) do
    case resolve(target, opts) do
      {:ok, pid, service} ->
        cond do
          method == :unsubscribe and Keyword.get(opts, :observation_peer, pid) != pid ->
            {:error, Error.new(:observation_peer_changed)}

          function_exported?(service, method, length(args) + 1) ->
            apply(service, method, [pid | args])

          true ->
            observation_not_started(Error.new(:observation_unsupported))
        end

      {:error, %Error{} = error} ->
        observation_not_started(error)
    end
  catch
    :exit, _ -> {:error, Error.new(:target_unavailable)}
  end

  defp observation_not_started(error),
    do: {:error, %{error | details: Map.put(error.details, "observation", "not_started")}}

  defp resource_ids(opts) do
    opts
    |> Keyword.put_new_lazy(:request_id, &id/0)
    |> Keyword.put_new_lazy(:attempt_id, &id/0)
    |> Keyword.put_new_lazy(:trace, fn ->
      %Snakepit.Core.Trace{
        trace_id: id(),
        span_id: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      }
    end)
  end

  defp id, do: :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
end
