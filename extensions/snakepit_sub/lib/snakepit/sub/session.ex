defmodule Snakepit.Sub.Session do
  @moduledoc """
  A long-lived owner for a single Direct child. The protocol adapter owns
  bounded console drain, session monitoring and the authenticated bootstrap.
  It must link its lifetime to this owner and exit on loss. No RPC is made
  through the owner. Endpoint death tears down this session only.
  """
  use GenServer
  alias Snakepit.Sub.Direct
  alias Snakepit.Worker.{Endpoint, Transport}
  alias Snakepit.Core.Error

  @callback bootstrap(Sub.handle(), struct(), keyword()) ::
              {:ok, pid(), keyword()} | {:error, Error.t()}

  def start_link(plan, opts, adapter) do
    GenServer.start_link(__MODULE__, {plan, opts, adapter}, timeout: 30_000)
  end

  def endpoint(owner), do: GenServer.call(owner, :endpoint)

  @impl true
  def init({plan, opts, adapter}) do
    Process.flag(:trap_exit, true)
    policy = %{lifetime: :vm_bound, containment: Keyword.get(opts, :containment, :root),
               recovery: :none}
    case Direct.acquire(policy, opts[:executable], Keyword.get(opts, :argv, []),
                        Keyword.get(opts, :spawn_options, [])) do
      {:ok, handle} ->
        with {:ok, %{freshness: :authoritative, attached?: true, phase: phase}}
               when phase in [:starting, :running] <- Direct.observe(policy, handle),
             {:ok, channel, binding_opts} when is_pid(channel) <- adapter.bootstrap(handle, plan, opts),
             {:ok, %{freshness: :authoritative, phase: :running, attached?: true}} <-
               Direct.observe(policy, handle),
             endpoint_opts = binding_opts
               |> Keyword.merge(Keyword.take(opts, [:binding]))
               |> Keyword.merge(catalog: opts[:catalog], principal_resolver: opts[:principal_resolver],
                                admission_policy: opts[:admission_policy],
                                admission_mode: Keyword.get(opts, :admission_mode, :contract_bound)),
             {:ok, config} <- Transport.endpoint(plan.id, plan.transport, endpoint_opts),
             {:ok, endpoint} <- Endpoint.start_link(Keyword.put(config, :authority_id, plan.authority)) do
          Process.monitor(channel)
          {:ok, %{handle: handle, endpoint: endpoint, channel: channel}}
        else
          _ ->
            cleanup(handle)
            {:stop, Error.new(:bootstrap_failed)}
        end

      {:error, _} -> {:stop, Error.new(:acquisition_unconfirmed)}
    end
  end

  @impl true
  def handle_call(:endpoint, _, state), do: {:reply, state.endpoint, state}

  @impl true
  def handle_info({:EXIT, pid, _}, state) when pid in [state.endpoint, state.channel],
    do: {:stop, :shutdown, state}
  def handle_info({:DOWN, _, :process, pid, _}, %{channel: pid} = state),
    do: {:stop, :shutdown, state}
  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state) do
    Process.exit(state.endpoint, :kill)
    cleanup(state.handle)
  end

  defp cleanup(handle) do
    Direct.terminate(handle)
    case Direct.await_cleanup(handle, 2_000) do
      {:confirmed, _} -> Sub.forget(handle)
      {:unresolved, _} -> :unresolved
    end
  end

  @impl true
  def format_status(_), do: :redacted
end
