defmodule Snakepit.Sub.CLI do
  @moduledoc """
  One-shot backend contract. A context owns a command specification, never
  a persistent guest. Each accepted attempt acquires a fresh Sub handle.
  No scope, live references or session Hello. The codec receives portable
  values. It cannot choose the executable or override containment.
  """
  alias Snakepit.Core.{Error, Operation, Value}
  @callback argv(Operation.t()) :: {:ok, [binary()]} | {:error, Error.t()}
  @callback decode(Sub.Contract.Result.t(), binary()) :: {:ok, Value.t()} | {:error, Error.t()}

  def start_link(_, _), do: Error.deferred("cli.run_once")
  def pin(_, _), do: Error.deferred("cli.run_once")

  # Cessation, output completeness and program-level success are distinct.
  def settle(%{output_complete?: true, cleanup: {:confirmed, _}} = result, stdout, codec)
      when is_binary(stdout), do: codec.decode(result, stdout)
  def settle(_, _, _), do: {:error, Error.new(:incomplete_command_evidence)}
end
