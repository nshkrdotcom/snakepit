defmodule Snakepit do
  @moduledoc """
  Local host API. Submit returns a structured outcome. Any lost coordinator
  response after a submit is conservatively unknown. Request ids identify one
  live call under its caller: use fresh ids; they are not stored deduplication keys.
  """
  alias Snakepit.Contract.{Error, Outcome, Request, Scope, Ticket}

  @spec monotonic_ms() :: integer()
  def monotonic_ms, do: System.monotonic_time(:millisecond)

  @spec submit(GenServer.server(), Request.t()) :: Outcome.t()
  def submit(server, %Request{} = request) do
    now = monotonic_ms()

    cond do
      not is_integer(request.deadline_ms) -> Outcome.failure(:rejected, :invalid_request)
      request.deadline_ms <= now -> Outcome.failure(:rejected, :deadline)
      request.deadline_ms - now > 4_294_967_295 -> Outcome.failure(:rejected, :invalid_deadline)
      true -> submit_before(server, request, request.deadline_ms - now)
    end
  end

  def submit(_server, _), do: Outcome.failure(:rejected, :invalid_request)

  @doc """
  Start work as its owner and return after admission, without waiting on the
  guest. An accepted request consumes the same pending or active allowance as
  submit/2. Acceptance is not a guest result or a new timeout budget. The owner
  can cancel or close a scope while the request is outstanding. Admission is
  disabled before alias creation in the closed profile.
  """
  @spec start_request(GenServer.server(), Request.t()) :: {:ok, Ticket.t()} | Outcome.t()
  def start_request(_server, %Request{}), do: Outcome.failure(:rejected, :not_implemented)
  def start_request(_server, _request), do: Outcome.failure(:rejected, :invalid_request)

  @doc """
  Await one accepted request in its originating process. In the enabled
  profile, a wait consumes only the original remaining budget and deactivates
  the owner's alias on terminal delivery or abandonment. A timeout cannot
  imply physical cessation or authorize replay. This skeleton issues no tickets.
  """
  @spec await(Ticket.t()) :: Outcome.t()
  def await(%Ticket{owner: owner}) when owner != self(),
    do: Outcome.failure(:rejected, :not_owner)

  def await(%Ticket{}), do: Outcome.failure(:rejected, :not_implemented)
  def await(_ticket), do: Outcome.failure(:rejected, :invalid_ticket)

  @spec open_scope(GenServer.server(), keyword()) :: {:ok, Scope.t()} | {:error, Error.t()}
  def open_scope(server, opts \\ [])
  def open_scope(server, []), do: call(server, :open_scope)
  def open_scope(_server, _opts), do: {:error, Error.new(:invalid_options)}

  @spec close_scope(GenServer.server(), Scope.t()) ::
          :ok | {:pending, binary()} | {:error, Error.t()}
  def close_scope(server, %Scope{} = scope), do: call(server, {:close_scope, scope})
  def cancel(server, id), do: call(server, {:cancel, id})

  @doc "Push streaming remains unavailable until the binding proves bounded window and cancellation conformance."
  @spec stream(GenServer.server(), Request.t(), (Snakepit.Contract.StreamEvent.t() -> term())) ::
          Outcome.t()
  def stream(_server, _request, _on_event), do: Outcome.failure(:rejected, :not_implemented)

  @doc "The future causal callback gateway will validate scope, exact attempt and remaining budget."
  @spec register_callback(
          GenServer.server(),
          Scope.t(),
          (Snakepit.Value.t() -> Snakepit.Value.t()),
          keyword()
        ) ::
          {:ok, Snakepit.Contract.Registration.t()} | {:error, Error.t()}
  def register_callback(_server, _scope, _fun, _opts), do: {:error, Error.new(:not_implemented)}

  defp submit_before(server, request, remaining) do
    # GenServer.call uses a process alias on supported OTP. On timeout, discard
    # late messages and conservatively report possible dispatch.
    case call(server, {:submit, request}, remaining) do
      {:error, %Error{code: :runtime_lost}} -> Outcome.failure(:unknown, :runtime_lost)
      {:error, %Error{code: :call_timeout}} -> Outcome.failure(:unknown, :deadline)
      {:error, %Error{} = err} -> %Outcome{status: :rejected, error: err}
      %Outcome{} = outcome -> outcome
    end
  end

  defp call(server, message, timeout \\ :infinity) do
    local =
      cond do
        is_pid(server) -> node(server) == node()
        is_atom(server) -> true
        match?({:via, Registry, {name, _}} when is_atom(name), server) -> true
        true -> false
      end

    if local do
      try do
        GenServer.call(server, message, timeout)
      catch
        :exit, {:timeout, _} -> {:error, Error.new(:call_timeout)}
        :exit, _ -> {:error, Error.new(:runtime_lost)}
      end
    else
      {:error, Error.new(:invalid_authority)}
    end
  end
end
