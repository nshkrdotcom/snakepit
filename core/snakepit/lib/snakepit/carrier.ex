defmodule Snakepit.Carrier do
  @moduledoc "Opaque bounded conversation effects, prepared before acquisition and bound once to its original identity."
  @type carrier_state :: term()
  @type bootstrap_action :: :none | {:managed_stdin, binary()} | {:inherited_bootstrap, term()}
  @callback open(term(), map()) :: {:ok, carrier_state(), bootstrap_action()} | {:error, term()}
  @callback bind(carrier_state(), map()) :: {:ok, carrier_state(), map()} | {:error, term()}
  @callback send_frame(carrier_state(), binary()) :: {:accepted | :busy | :lost, carrier_state()}
  @callback handle_info(carrier_state(), term()) :: {:frame, binary(), carrier_state()} |
    {:lost, carrier_state()} | {:noop, carrier_state()} | :unmatched
  @callback close(carrier_state()) :: :ok
  @callback handle(carrier_state()) :: term()
  @optional_callbacks handle: 1
  alias Snakepit.Carrier.{LocalPort, LocalSocket}

  def open(channel, context) when is_map(context) do
    with {:ok, module, spec} <- resolve(channel),
         {:ok, state, bootstrap} <- module.open(spec, context) do
      {:ok, module, state, bootstrap}
    else _ -> {:error, :carrier_preparation_failed} end
  end
  def open(_, _), do: {:error, :invalid_carrier_context}

  def deadline(state, end_at) when is_map(state) and is_integer(end_at), do: Map.put(state, :deadline, end_at)

  def resolve(:local) do
    if LocalSocket.available?(), do: {:ok, LocalSocket, :abstract}, else: {:error, :local_channel_unavailable}
  end
  def resolve({:local, path}) when is_binary(path), do: resolve({:carrier, LocalPort, path})
  def resolve({:carrier, module, spec}) do
    if valid?(module, spec), do: {:ok, module, spec}, else: {:error, :invalid_carrier}
  end
  def resolve(_), do: {:error, :invalid_carrier}
  def valid_module?(module) when is_atom(module) and module not in [nil, true, false],
    do: Code.ensure_loaded?(module) and Enum.all?([open: 2, bind: 2, send_frame: 2, handle_info: 2, close: 1],
      fn {name, arity} -> function_exported?(module, name, arity) end)
  def valid_module?(_), do: false
  def valid?(module, spec) do
    valid_module?(module) and (not function_exported?(module, :valid_spec?, 1) or module.valid_spec?(spec) === true)
  rescue _ -> false end
end
