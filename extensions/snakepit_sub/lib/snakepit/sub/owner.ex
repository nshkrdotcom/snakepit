defmodule Snakepit.Sub.Owner do
  @moduledoc """
  Managed startup seam. Must return the attached endpoint PID only after
  launch, containment confirmation and authenticated peer readiness.
  Never launch a child until its bootstrap and teardown paths are installed.
  """
  alias Snakepit.Core.Error

  def start_link(%{custody: :sub_direct, transport: route}, opts) do
    case Keyword.fetch(opts, :executable) do
      {:ok, executable} when is_binary(executable) ->
        if Path.type(executable) == :absolute,
          do: Error.deferred("sub_direct.bootstrap.#{route}"),
          else: {:error, Error.new(:invalid_executable)}
      _ -> {:error, Error.new(:missing_executable)}
    end
  end

  def start_link(%{custody: :sub_independent}, _),
    do: Error.deferred("sub_independent.prepare")

  # Preserve ambiguity across supervisor restarts. The actual anchor is
  # local protected data and never part of a guest request.
  def recovery_step(:planned), do: :persist_anchor
  def recovery_step(:persisted), do: :prepare
  def recovery_step(:prepared), do: :start_once
  def recovery_step(:uncertain), do: :reconcile_original_identity
  def recovery_step(:surviving), do: :fence_controller
  def recovery_step(:fenced), do: :reauthenticate_guest
  def recovery_step(:authenticated), do: :issue_new_endpoint
  def recovery_step(_), do: :quarantine
end
