defmodule Snakepit.Carrier do
  @moduledoc "Opaque bounded conversation effects, prepared before acquisition and bound once to its original identity."
  @type carrier_state :: term()
  @type bootstrap_action :: :none | {:managed_stdin, binary()} | {:inherited_bootstrap, term()}
  @callback open(term(), map()) :: {:ok, carrier_state(), bootstrap_action()} | {:error, term()}
  @callback bind(carrier_state(), map()) :: {:ok, carrier_state(), map()} | {:error, term()}
  @callback send_frame(carrier_state(), binary()) :: {:accepted | :busy | :lost, carrier_state()}
  @callback handle_info(carrier_state(), term()) ::
              {:frame, binary(), carrier_state()}
              | {:lost, carrier_state()}
              | {:noop, carrier_state()}
              | :unmatched
  @callback close(carrier_state()) :: :ok | :unresolved
  @callback handle(carrier_state()) :: term()
  @callback handoff(carrier_state(), pid()) :: :ok | {:error, term()}
  @callback retirement(carrier_state()) :: pid() | port() | nil
  @optional_callbacks handle: 1, handoff: 2, retirement: 1
  alias Snakepit.Carrier.{LocalPort, LocalSocket}

  def open(channel, context) when is_map(context) do
    case resolve(channel) do
      {:ok, module, spec} ->
        case module.open(spec, context) do
          {:ok, state, bootstrap} -> {:ok, module, state, bootstrap}
          {:error, _} -> {:error, :carrier_preparation_failed}
          _ -> raise ArgumentError, "unobserved carrier preparation result"
        end

      _ ->
        {:error, :carrier_preparation_failed}
    end
  end

  def open(_, _), do: {:error, :invalid_carrier_context}

  def deadline(state, end_at, body_limit)
      when is_map(state) and is_integer(end_at) and is_integer(body_limit) and
             body_limit in 5..8_388_608,
      do: state |> Map.put(:deadline, end_at) |> Map.put(:body_limit, body_limit)

  @doc false
  def handoff(module, state, recipient) do
    if function_exported?(module, :handoff, 2), do: module.handoff(state, recipient), else: :ok
  end

  @doc false
  def resource(module, state) do
    if function_exported?(module, :retirement, 1), do: module.retirement(state), else: nil
  end

  @doc false
  def monitor(resource) when is_pid(resource), do: Process.monitor(resource)
  def monitor(resource) when is_port(resource), do: :erlang.monitor(:port, resource)
  def monitor(_), do: nil

  @doc false
  def retire(module, state) do
    # This runs only in the charged preparation/retirement worker. A close
    # request or deadline is not disposal of its original concrete owner.
    resource = resource(module, state)
    monitor = monitor(resource)

    result =
      try do
        module.close(state)
      rescue
        _ -> :unresolved
      catch
        _, _ -> :unresolved
      end

    if monitor do
      receive do
        {:DOWN, ^monitor, _, ^resource, _} -> :ok
      end
    end

    if result == :ok, do: :ok, else: :unresolved
  rescue
    _ -> :unresolved
  catch
    _, _ -> :unresolved
  end

  def resolve(:local) do
    if LocalSocket.available?(),
      do: {:ok, LocalSocket, :abstract},
      else: {:error, :local_channel_unavailable}
  end

  def resolve({:local, path}) when is_binary(path), do: resolve({:carrier, LocalPort, path})

  def resolve({:carrier, module, spec}) do
    if valid?(module, spec), do: {:ok, module, spec}, else: {:error, :invalid_carrier}
  end

  def resolve(_), do: {:error, :invalid_carrier}

  def valid_module?(module) when is_atom(module) and module not in [nil, true, false],
    do:
      Code.ensure_loaded?(module) and
        Enum.all?(
          [open: 2, bind: 2, send_frame: 2, handle_info: 2, close: 1],
          fn {name, arity} -> function_exported?(module, name, arity) end
        )

  def valid_module?(_), do: false

  def valid?(module, spec) do
    valid_module?(module) and
      (not function_exported?(module, :valid_spec?, 1) or module.valid_spec?(spec) === true)
  rescue
    _ -> false
  end
end
