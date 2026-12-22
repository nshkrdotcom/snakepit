defmodule Snakepit.Sub.Binding do
  @moduledoc """
  Endpoint-local correlation for a single linked session. Keep the returned
  state in the process that bound the handle. Each lane holds one ticket
  through completion. A DOWN prompts validation on this same binding.
  Retirement returns all unresolved tags for reconciliation by the authority.
  """
  @enforce_keys [:owner, :ref]
  defstruct [:owner, :ref, pending: %{}]

  def start(%{exe: exe, argv: argv, session: id}, at) do
    Sub.spawn_async(exe, argv,
      session_id: id,
      owner: self(),
      owner_death: :terminate,
      containment: :group,
      env_mode: :replace,
      env: %{},
      stdin: :pipe,
      stdout: :capture,
      stderr: :capture,
      output: %{bytes: 524_288, overflow: :block, retention_ms: 10_000},
      deadline: at
    )
  end

  def bind(handle) do
    with {:ok, ref} <- Sub.bind(handle), do: {:ok, %__MODULE__{owner: self(), ref: ref}}
  end

  def submit(binding, command, at, trace \\ nil)

  def submit(%__MODULE__{owner: owner, ref: ref, pending: pending} = state, command, at, trace)
      when owner == self() and not is_nil(ref) do
    lane = lane(command)

    cond do
      lane == :unsupported ->
        {:error, :unsupported}

      Map.has_key?(pending, lane) ->
        {:error, :busy}

      true ->
        case Sub.submit(ref, command, deadline: at, trace: trace) do
          {:ok, ticket} ->
            {:ok, %{state | pending: Map.put(pending, lane, {ticket, tag(command)})}}

          {:error, %{code: :stale_attachment}} ->
            {:lost, Map.new(pending, fn {k, {_, value}} -> {k, value} end),
             %{state | ref: nil, pending: %{}}}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  def submit(%__MODULE__{}, _, _, _), do: {:error, :unavailable}

  def receive_reply(
        %__MODULE__{owner: owner, pending: pending} = state,
        {:sub_reply, ticket, result}
      )
      when owner == self() do
    case Enum.find(pending, fn {_, {expected, _}} -> expected === ticket end) do
      nil ->
        :unmatched

      {lane, {_, tag}} ->
        {:ok, tag, result, %{state | pending: Map.delete(pending, lane)}}
    end
  end

  defp tag({:write, bytes, opts}),
    do: {:write, opts[:op_id], opts[:expected_offset], byte_size(bytes)}

  defp tag(command), do: command

  defp lane({:read, channel, _, _}) when channel in [:stdout, :stderr], do: channel
  defp lane({:ack, channel, _}) when channel in [:stdout, :stderr], do: channel
  defp lane({:write, _, _}), do: :stdin
  defp lane({op, _}) when op in [:write_status, :await_write], do: :receipt
  defp lane({:wait, scope}) when scope in [:root, :final], do: scope
  defp lane({:ack_monitor, _, _}), do: :event
  defp lane({:demonitor, _}), do: :subscription
  defp lane(op) when op in [:monitor, :status, :cancel, :kill, :close_stdin, :forget], do: op
  defp lane(_), do: :unsupported
end
