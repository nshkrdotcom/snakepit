defmodule Snakepit.Binding.Guest do
  @moduledoc "Protocol 4 binding for an externally provisioned SDK guest. It owns a conversation, never a process."
  @behaviour Snakepit.Core.Binding
  alias Snakepit.Core.{Contract, Error, GuestMessage, GuestSession, Request}
  alias Snakepit.Binding.Guest.Session
  def validate_options(options) when is_map(options) do
    allowed = [:profile, :channel, :transport_config, :authority_id, :authority_epoch, :operations]
    profile = if(is_map(options[:profile]), do: Map.put(options.profile, :channel, options[:channel]))
    if Map.keys(options) -- allowed == [] and is_map(profile) and GuestSession.profile?(profile) and
         Contract.id?(profile[:id]) and GuestMessage.digest?(profile[:release]) and GuestMessage.digest?(profile[:digest]) and
         Contract.id?(options[:authority_id]) and GuestMessage.nonce?(options[:authority_epoch]) and
         match?({:carrier, Snakepit.Carrier.TLS, %{role: :dial}}, options[:channel]) and
         Snakepit.Carrier.valid?(Snakepit.Carrier.TLS, elem(options.channel, 2)) and
         is_map(Map.get(options, :transport_config, %{})),
      do: {:ok, Map.put_new(options, :transport_config, %{})},
      else: {:error, Error.new(:invalid_guest_binding)}
  end
  def validate_options(_), do: {:error, Error.new(:invalid_guest_binding)}
  @impl true
  def connect(options) do
    end_at = System.monotonic_time(:millisecond) + 10_000
    with {:ok, options} <- validate_options(options) do
      prepared = Snakepit.Worker.Endpoint.Connections.prepare(binding: __MODULE__,
        id: options.profile.id, authority_id: options.authority_id)
      with {:ok, generation} <- Snakepit.Worker.Endpoint.Connections.claim(prepared[:connection_owner], end_at),
        do: connect_for(options, self(), end_at, generation)
    end
  end
  @doc false
  def connect_for(options, owner, end_at, generation) when is_pid(owner) and is_integer(end_at) do
    with {:ok, options} <- validate_options(options),
         {:ok, pid} <- Snakepit.Worker.Endpoint.Connections.open(generation, options, end_at) do
      monitor = Process.monitor(pid)
      result = try do
        Session.ready(pid, end_at)
      catch :exit, _ -> {:error, Snakepit.Core.Error.new(:startup_expired)} end
      case result do
        {:ok, hello} ->
          Process.demonitor(monitor, [:flush])
          {:ok, pid, hello}
        error ->
          Session.abandon(pid)
          # The charged connection worker retains this original Session and
          # carrier after readiness/caller expiry until actual termination.
          receive do {:DOWN, ^monitor, :process, ^pid, _} -> error end
      end
    else
      {:error, %Error{}} = error -> error
      {:error, reason} when reason in [:original_connection_generation_unresolved,
        :original_connection_deadline, :original_connection_owner_unavailable] -> {:error, Error.new(reason)}
      _ -> {:error, Error.new(:carrier_preparation_failed)}
    end
  end
  @impl true
  def execute(pid, %Request{} = request), do: Session.execute(pid, request)
  @impl true
  def disconnect(pid), do: Session.close(pid)
  @impl true
  def abandon(pid), do: Session.abandon(pid)
end
