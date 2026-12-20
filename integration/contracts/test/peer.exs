defmodule Contract.Peer do
  @moduledoc "A foreign effect journal with an explicit reply barrier. No access to endpoint state."
  @behaviour Snakepit.Core.Binding
  alias Snakepit.Core.{Error, Outcome}

  def connect(opts) do
    {:ok, opts, %{worker_id: opts.id, incarnation_id: opts.incarnation,
      capabilities: %{"capability_schema" => "snakepit.capabilities/1",
                      "operations" => %{"reference" => true}}}}
  end
  def disconnect(_), do: :ok

  def execute(peer, request) do
    op = request.operation
    Agent.update(peer.book, &[{peer.id, request.attempt_id, op.payload} | &1])
    reply = Outcome.completed(request, op.payload)
    case op.name do
      "park" ->
        send(peer.test, {:committed, request.attempt_id, self()})
        receive do
          :reply -> reply
        after
          10_000 -> exit(:barrier_expired)
        end
      "fail" -> Outcome.failed(request, Error.new(:domain_error))
      "drop" -> {:error, :possibly_dispatched, Error.new(:connection_lost)}
      "wrong" -> %{reply | attempt_id: "unrelated"}
      "wrong_request" -> %{reply | request_id: "unrelated"}
      "wrong_trace" -> %{reply | trace: %{reply.trace | trace_id: String.duplicate("1", 32)}}
      "crash" -> exit(:peer_lost)
      "echo" -> reply
    end
  end
end

defmodule Contract.IntegerEcho do
  @behaviour Snakepit.Core.Definition
  def lower(d, input, false), do: {:ok, %Snakepit.Core.Operation{
    namespace: "reference", name: "echo", payload: input, ref: d.ref}}
  def validate_result(_, value), do: if(is_integer(value), do: :ok, else: :error)
end

defmodule Contract.Client do
  import ExUnit.Callbacks
  alias Snakepit.Core.{Operation, Request, Trace}
  alias Snakepit.Lite

  def start(id, book, profile \\ :direct) do
    host = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: {:host, id})
    opts = [authority: "contract", id: id, custody: :attached, transport: :socket,
      binding: Contract.Peer, binding_options: %{id: id, test: self(), book: book, incarnation: identity()}]
    case profile do
      :direct ->
        {:ok, client} = Lite.connect(host, [admission_mode: :trusted_dynamic] ++ opts)
        fn request -> Lite.invoke(client, request) end
      :typed ->
        alias Snakepit.Core.{Admission, Catalog, Definition, Invocation, OperationRef}
        ref = OperationRef.new("echo", "integer")
        {:ok, catalog} = Catalog.new("typed", id, [%Definition{ref: ref, binding_id: "int",
          adapter: Contract.IntegerEcho, spec: %{}}])
        policy = fn request, authority, access ->
          {:ok, %Admission.Evidence{authority: authority, deployment_id: id,
               bindings: Catalog.bindings(catalog), isolation: :external},
           %Admission.Grant{authority: authority, deployment_id: id, request: request, access: access}}
        end
        {:ok, client} = Lite.connect(host, [catalog: catalog, admission_policy: policy] ++ opts)
        fn req -> Lite.invoke(client, %{req | operation: %Invocation{ref: ref, input: req.operation.payload}}) end
    end
  end

  def request(name, value, budget \\ 5_000) do
    %Request{operation: %Operation{namespace: "reference", name: name, payload: value},
             request_id: identity(), attempt_id: identity(), budget_ms: budget,
             trace: %Trace{trace_id: identity(), span_id: binary_part(identity(), 0, 16)}}
  end

  def identity, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
  def history(book), do: Agent.get(book, &Enum.reverse/1)
end
