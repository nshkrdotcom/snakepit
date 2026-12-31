defmodule Snakepit.Binding.Guest do
  @moduledoc "Protocol 4 binding for an externally provisioned SDK guest. It owns a conversation, never a process."
  @behaviour Snakepit.Core.Binding
  alias Snakepit.Core.{Error, GuestSession, Request}
  alias Snakepit.Binding.Guest.Session
  def validate_options(options) when is_map(options) do
    allowed = [:profile, :channel, :transport_config, :authority_id, :authority_epoch, :operations]
    profile = if(is_map(options[:profile]), do: Map.put(options.profile, :channel, options[:channel]))
    if Map.keys(options) -- allowed == [] and is_map(profile) and GuestSession.profile?(profile) and
         match?({:carrier, Snakepit.Carrier.TLS, %{role: :dial}}, options[:channel]) and
         Snakepit.Carrier.valid?(Snakepit.Carrier.TLS, elem(options.channel, 2)) and
         is_map(Map.get(options, :transport_config, %{})),
      do: {:ok, options}, else: {:error, Error.new(:invalid_guest_binding)}
  end
  def validate_options(_), do: {:error, Error.new(:invalid_guest_binding)}
  @impl true
  def connect(options), do: connect_for(options, self(), System.monotonic_time(:millisecond) + 10_000)

  @doc false
  def connect_for(options, owner, end_at) when is_pid(owner) and is_integer(end_at) do
    with {:ok, options} <- validate_options(options),
         true <- Process.alive?(owner) and System.monotonic_time(:millisecond) < end_at,
         {:ok, pid} <- GenServer.start(Session, {options, owner, end_at}) do
      monitor = Process.monitor(pid)
      result = try do Session.ready(pid)
        catch :exit, _ -> {:error, Error.new(:carrier_preparation_failed)} end
      case result do
        {:ok, hello} -> Process.demonitor(monitor, [:flush]); {:ok, pid, hello}
        error ->
          Session.abandon(pid)
          # A control acknowledgement is earlier than terminate/physical
          # carrier retirement. The original connector retains that debt.
          receive do {:DOWN, ^monitor, :process, ^pid, _} -> :ok end
          error
      end
    else
      false -> {:error, Error.new(:deadline_exceeded)}
      error -> error
    end
  end
  @impl true
  def execute(pid, %Request{} = request), do: Session.execute(pid, request)
  @impl true
  def disconnect(pid), do: Session.close(pid)
  @impl true
  def abandon(pid), do: Session.abandon(pid)
end
