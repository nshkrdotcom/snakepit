defmodule Snakepit.Pool.Coordinator do
  @moduledoc """
  Sole local scope owner. A VM monitor ties each scope to the caller. Admission
  to the real profile remains closed until the lifecycle and channel proofs exist.
  The model exposes the effect protocol without simulating a production channel.
  When enabled, one earliest-deadline timer wakes the model and each dispatch
  rechecks its original deadline. Production ingress must reject overload before
  enqueuing an unbounded mailbox message. A mailbox length observation cannot
  atomically reserve that capacity. Submit uses a monitored alias and a bounded
  wait; currently the server executes only immediate local scope/validation work.
  """
  use GenServer
  alias Snakepit.Contract.{Error, Outcome, Scope}
  alias Snakepit.Pool.Model
  alias Snakepit.Runtime

  def start_link({registry, _authority, pool, _run, _limits} = args) do
    GenServer.start_link(__MODULE__, args, name: Runtime.pool(registry, pool))
  end

  @impl true
  def init({_registry, authority, pool, _run, limits}) do
    {:ok,
     %{model: Model.new(authority, pool, Runtime.identity(), limits), owners: %{}, monitors: %{}}}
  end

  @impl true
  def handle_call(:open_scope, {owner, _}, state) do
    m = state.model
    scope = %Scope{authority: m.authority, pool: m.pool, epoch: m.epoch, id: Runtime.identity()}

    case Model.step(m, {:open, scope}, Snakepit.monotonic_ms()) do
      {model, []} ->
        ref = Process.monitor(owner)

        state = %{
          state
          | model: model,
            owners: Map.put(state.owners, scope.id, {owner, ref}),
            monitors: Map.put(state.monitors, ref, scope)
        }

        {:reply, {:ok, scope}, state}

      {_, [{:open_error, code}]} ->
        {:reply, {:error, Error.new(code)}, state}
    end
  end

  def handle_call({:close_scope, %Scope{} = scope}, {caller, _}, state) do
    case {Map.get(state.owners, scope.id), state.model.scopes[scope.id]} do
      {{^caller, ref}, %{scope: ^scope}} ->
        {model, effects} = Model.step(state.model, {:close, scope}, Snakepit.monotonic_ms())

        if {:closed, scope} in effects do
          Process.demonitor(ref, [:flush])
          {:reply, :ok, forget(%{state | model: model}, scope.id, ref)}
        else
          {:reply, {:pending, scope.id}, %{state | model: model}}
        end

      {{_, _}, %{scope: ^scope}} ->
        {:reply, {:error, Error.new(:not_owner)}, state}

      _ ->
        {:reply, {:error, Error.new(:stale_scope)}, state}
    end
  end

  def handle_call({:submit, request}, {owner, _}, state) do
    # The closed profile has no provisioned workers. Validate via the same pure
    # machine, discard its proposed queue change and reject before executing effects.
    outcome =
      case request.scope do
        %Scope{id: id} = scope ->
          case {state.model.scopes[id], state.owners[id]} do
            {%{scope: ^scope}, {^owner, _}} -> closed_admission(state.model, request)
            {%{scope: ^scope}, {_, _}} -> Outcome.failure(:rejected, :not_owner)
            _ -> Outcome.failure(:rejected, :stale_scope)
          end

        _ ->
          closed_admission(state.model, request)
      end

    {:reply, outcome, state}
  end

  def handle_call({:cancel, _request_id}, _, state),
    do: {:reply, {:error, Error.new(:unknown_request)}, state}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.get(state.monitors, ref) do
      nil ->
        {:noreply, state}

      scope ->
        {model, _effects} = Model.step(state.model, {:owner_down, scope}, Snakepit.monotonic_ms())
        {:noreply, forget(%{state | model: model}, scope.id, ref)}
    end
  end

  defp closed_admission(model, request) do
    case Model.step(model, {:submit, request}, Snakepit.monotonic_ms()) do
      {_, [{:reply, _, %Outcome{} = rejected}]} -> rejected
      {_, [{:submission_error, %Outcome{} = rejected}]} -> rejected
      _ -> Outcome.failure(:rejected, :not_implemented)
    end
  end

  defp forget(state, id, ref),
    do: %{state | owners: Map.delete(state.owners, id), monitors: Map.delete(state.monitors, ref)}
end
