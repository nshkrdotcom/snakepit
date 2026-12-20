defmodule Snakepit.Sub.Owner do
  @moduledoc """
  Managed startup seam. Return a session owner only after
  launch, containment confirmation and authenticated peer readiness.
  Never launch a child until its bootstrap and teardown paths are installed.
  """
  alias Snakepit.Core.Error

  def start_link(%{custody: :sub_direct, transport: route} = plan, opts) do
    case Keyword.fetch(opts, :executable) do
      {:ok, executable} when is_binary(executable) ->
        adapter = opts[:bootstrap]
        cond do
          Path.type(executable) != :absolute -> {:error, Error.new(:invalid_executable)}
          not is_atom(adapter) or is_nil(adapter) or not Code.ensure_loaded?(adapter) or
              not function_exported?(adapter, :bootstrap, 3) ->
            Error.deferred("sub_direct.bootstrap.#{route}")
          true -> Snakepit.Sub.Session.start_link(plan, opts, adapter)
        end
      _ -> {:error, Error.new(:missing_executable)}
    end
  end

  def start_link(%{custody: :sub_independent}, _),
    do: Error.deferred("sub_independent.prepare")

  def endpoint(pid), do: Snakepit.Sub.Session.endpoint(pid)

  # Independent plan/prepare/start must not depend on private Sub modules.
  # A future Full provider stores its protected anchor before prepare and
  # reconciles by the original identity after any ambiguous acquisition.
end
