defmodule Snakepit.GRPC.Binding.Connection do
  @moduledoc false
  @enforce_keys [:session]
  defstruct [:session]
end

defmodule Snakepit.GRPC.Binding do
  @moduledoc """
  First-class authenticated gRPC implementation of `Snakepit.Core.Binding`.

  `connect/1` takes `:endpoint`, `:worker_id`, `:token_file` and verified TLS
  options (`tls: [cacertfile: path]`, optionally client certfile/keyfile).
  `insecure_loopback: true` is an explicit development fixture restricted to
  literal `127.0.0.1` or `::1`. The host sets a finite gRPC receive budget.

  One endpoint owns one exclusive guest session. Calls are never replayed.
  Uncertain transport failures are `:possibly_dispatched`; the Worker decides
  eligibility and reclamation. Disconnect closes a channel and ends its lease,
  without acquiring authority to terminate an attached operating-system process.
  """
  @behaviour Snakepit.Core.Binding
  alias Snakepit.Core.{Error, Request}
  alias Snakepit.GRPC.{Codec, Session}
  alias __MODULE__.Connection

  def validate_options(opts), do: Snakepit.GRPC.Config.validate(opts)

  def endpoint(id, opts),
    do: Snakepit.Worker.Transport.endpoint(id, :grpc, Keyword.put(opts, :binding, __MODULE__))

  @impl true
  def connect(options), do: connect_session(options, nil)

  @impl true
  def connect_owned(options, proof) when is_binary(proof) and byte_size(proof) == 32,
    do: connect_session(options, proof)

  def connect_owned(_, _), do: {:error, Error.new(:launch_proof_required)}

  defp connect_session(options, proof) do
    with {:ok, session} <- Session.start(self(), options, proof),
         {:ok, hello} <- Session.hello(session) do
      {:ok, %Connection{session: session}, hello}
    else
      {:error, %Error{}} = error ->
        error

      _ ->
        {:error, Error.new(:connect_failed, "Could not establish an authenticated guest session")}
    end
  catch
    :exit, _ -> {:error, Error.new(:connect_failed, "Guest session process is unavailable")}
  end

  @impl true
  def execute(%Connection{session: session}, %Request{} = request) do
    started = System.monotonic_time(:millisecond)

    with :ok <- Request.validate(request),
         {:ok, lease} <- checkout(session, min(request.budget_ms, 1000)),
         remaining when remaining > 0 <-
           request.budget_ms - (System.monotonic_time(:millisecond) - started),
         true <- System.monotonic_time(:millisecond) < lease.expires_at,
         {:ok, encoded} <- Codec.request(%{request | budget_ms: remaining}),
         {:ok, frame} <-
           Codec.frame(Map.put(lease.fence, "request", encoded), lease.max_frame_bytes) do
      # Everything above is local preflight. Once the real gRPC call is made,
      # transport failures cannot establish that execution did not start.
      sent_at = System.monotonic_time(:millisecond)
      timeout = request.budget_ms - (sent_at - started)

      if timeout > 0 and sent_at < lease.expires_at do
        settle(session, lease, frame, request, timeout)
      else
        {:error, :not_dispatched, Error.new(:deadline_exceeded, "Budget elapsed before dispatch")}
      end
    else
      {:error, %Error{} = error} ->
        {:error, :not_dispatched, error}

      _ ->
        {:error, :not_dispatched,
         Error.new(:session_lost, "Session or remaining budget is unavailable")}
    end
  end

  def execute(_, _),
    do:
      {:error, :not_dispatched,
       Error.new(:invalid_request, "Expected a channel connection and Core Request")}

  defp settle(session, lease, frame, request, timeout) do
    result =
      with {:ok, reply} <- Session.rpc(:invoke, lease.channel, frame, lease.metadata, timeout),
           {:ok, body} <- Codec.unframe(reply, lease.max_frame_bytes),
           :ok <- Codec.fence(body, lease.fence),
           true <- Codec.keys?(body, ~w(worker_id incarnation_id session_id outcome)),
           {:ok, outcome} <- Codec.outcome(body["outcome"], request, lease.hello) do
        {:ok, outcome}
      end

    case result do
      {:ok, outcome} ->
        if (outcome.status == :rejected and outcome.error) &&
             outcome.error.code in [:session_lost, "session_lost"],
           do: Session.lost(session)

        outcome

      _ ->
        Session.lost(session)

        {:error, :possibly_dispatched,
         Error.new(:transport_lost, "No validated invocation outcome was observed")}
    end
  end

  defp checkout(session, timeout) do
    Session.checkout(session, timeout)
  catch
    :exit, _ -> {:error, Error.new(:session_lost, "Guest session process is unavailable")}
  end

  @impl true
  def abandon(%Connection{session: session}) do
    Session.lost(session)
    Session.close(session)
  end

  def abandon(_), do: :ok

  @impl true
  def disconnect(%Connection{session: session}), do: Session.close(session)
  def disconnect(_), do: :ok
end
