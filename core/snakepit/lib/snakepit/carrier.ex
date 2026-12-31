defmodule Snakepit.Carrier do
  @moduledoc """
  Pluggable framed byte-carrier behaviour for serial guest channels.

  A carrier owns moving opaque length-prefixed PG3 frames (and the local
  bootstrap/bind/connect handshake when applicable) between `Snakepit.Worker.Guest`
  and a guest process, independently of process custody (`Snakepit.Custody`).
  """

  @type carrier_state :: term()
  @type open_result ::
          {:ok, carrier_state(), bootstrap :: binary(), pid :: pos_integer()}
          | {:error, term()}
  @type info_result ::
          {:frame, binary(), carrier_state()}
          | {:lost, carrier_state()}
          | {:noop, carrier_state()}
          | :unmatched

  @callback open(spec :: term(), pid :: pos_integer()) :: open_result()
  @callback send_frame(carrier_state(), frame :: binary()) ::
              {:accepted | :busy | :lost, carrier_state()}
  @callback handle_info(carrier_state(), message :: term()) :: info_result()
  @callback close(carrier_state()) :: :ok
  @callback handle(carrier_state()) :: term()
  @optional_callbacks handle: 1

  alias Snakepit.Carrier.{LocalPort, LocalSocket}

  @doc false
  def open(channel, pid) do
    with {:ok, mod, spec} <- resolve(channel) do
      case mod.open(spec, pid) do
        {:ok, state, <<_::640>> = bootstrap, ^pid} ->
          {:ok, mod, state, bootstrap}

        {:ok, state, _, _} ->
          mod.close(state)
          {:error, :invalid_carrier}

        _ ->
          {:error, :local_channel_unavailable}
      end
    end
  end

  @doc "Resolve a channel declaration into `{:ok, carrier_module, spec}`."
  def resolve(:local) do
    if LocalSocket.available?(),
      do: {:ok, LocalSocket, :abstract},
      else: {:error, :local_channel_unavailable}
  end

  def resolve({:local, path}) when is_binary(path), do: resolve({:carrier, LocalPort, path})

  def resolve({:carrier, module, spec}) do
    if valid?(module, spec),
      do: {:ok, module, spec},
      else: {:error, :invalid_carrier}
  end

  def resolve(_), do: {:error, :invalid_carrier}

  @doc "Return true if `module` is a loaded module implementing `Snakepit.Carrier`."
  def valid_module?(module) when is_atom(module) and module not in [nil, true, false] do
    Code.ensure_loaded?(module) and
      Enum.all?(
        [open: 2, send_frame: 2, handle_info: 2, close: 1],
        fn {fun, arity} -> function_exported?(module, fun, arity) end
      )
  end

  def valid_module?(_), do: false

  @doc "Validate a `{:carrier, module, spec}` declaration at admission time."
  def valid?(module, spec) do
    valid_module?(module) and
      (not function_exported?(module, :valid_spec?, 1) or module.valid_spec?(spec) === true)
  rescue
    _ -> false
  end
end
