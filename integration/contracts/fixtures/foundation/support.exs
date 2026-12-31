defmodule Foundation.Support do
  @moduledoc "Case-owned fixture helpers; no native or external-service assurance is inferred."
  import ExUnit.Callbacks
  alias Snakepit.Core.{Admission, Error, Principal}
  def id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
  def request(name \\ "echo", value \\ nil, budget \\ 5_000), do: Contract.Client.request(name, value, budget)
  def fence do
    incarnation = id()
    %{"worker_id" => "fixture", "authority_id" => "fixture-host", "authority_epoch" => id(),
      "session_id" => id(), "domain_epoch" => incarnation, "incarnation_id" => incarnation,
      "custody_ref" => nil}
  end
  def admission(request, fence \\ fence()) do
    access = %Admission.Access{principal: Principal.local(), dispatch: request.operation}
    evidence = %Admission.Evidence{authority: fence, deployment_id: "approved-fixture", bindings: %{}, isolation: :external}
    selection = %{authority: fence, access: access, deadline: 1000, caller_alive: true,
      lane_reserved: true, resources_authorized: true, session_live: true, profile: :trusted_dynamic}
    {selection, evidence}
  end
  def policy(deployment) do
    fn request, authority, access ->
      if access.principal == Principal.local() and access.dispatch.namespace == "reference" and
          access.dispatch.name in ~w(echo fail deny park drop wrong wrong_request wrong_trace crash invalid) do
        {:ok, %Admission.Evidence{authority: authority, deployment_id: deployment, bindings: %{}, isolation: :external},
          %Admission.Grant{authority: authority, deployment_id: deployment, request: request, access: access}}
      else {:error, Error.new(:admission_denied)} end
    end
  end
  def endpoint(options \\ []) do
    book = start_supervised!({Agent, fn -> [] end}, id: make_ref())
    worker = id()
    binding_options = %{id: worker, incarnation: id(), book: book, test: self()}
    {incarnation_source, options} = Keyword.pop(options, :incarnation_source)
    binding_options = if incarnation_source,
      do: Map.put(binding_options, :incarnation_source, incarnation_source), else: binding_options
    pid = start_supervised!({Snakepit.Worker.Endpoint,
      Keyword.merge([id: worker, authority_id: "fixture-host", binding: Foundation.Peer,
        binding_options: binding_options, admission_mode: :trusted_dynamic,
        admission_policy: policy(worker)], options)}, id: make_ref())
    :ok = Snakepit.Worker.Endpoint.await_ready(pid)
    {pid, book}
  end
  def history(book), do: Agent.get(book, &Enum.reverse/1)
  def settle(request, event, at, deadline) do
    Snakepit.Core.Authority.resolve(Snakepit.Core.Authority.dispatch(request), event,
      %{worker_id: "fixture", incarnation_id: "fixture-incarnation"}, at, deadline)
  end
  def hello_packet do
    corpus = Path.expand("../../../../contracts/frame-vectors.json", __DIR__) |> File.read!() |> JSON.decode!()
    Enum.find(corpus["vectors"], &(&1["name"] == "hello_linked_request"))["metadata"]
  end
  def host do
    System.fetch_env!("SNAKEPIT_FOUNDATION_HOST") |> File.read!() |> JSON.decode!()
  end
end

defmodule Foundation.Peer do
  @moduledoc "A separate case-owned effect journal; reply loss follows a committed marker."
  @behaviour Snakepit.Core.Binding
  alias Snakepit.Core.{Error, Outcome}
  def connect(options) do
    incarnation = if options[:incarnation_source],
      do: Agent.get_and_update(options.incarnation_source, fn [id | rest] -> {id, rest} end),
      else: options.incarnation
    {:ok, options, %{worker_id: options.id, incarnation_id: incarnation,
      capabilities: %{"serial" => true, "resources" => true, "capability_schema" => "snakepit.capabilities/1",
        "operations" => %{"reference" => true, "snakepit.resource" => true}}}}
  end
  def execute(peer, request) do
    Agent.update(peer.book, &[{request.request_id, request.attempt_id, request.operation} | &1])
    send(peer.test, {:foundation_effect, request.attempt_id, self()})
    case request.operation.name do
      "drop" -> {:error, :possibly_dispatched, Error.new(:connection_lost)}
      "fail" -> Outcome.failed(request, Error.new(:foreign_error, "known foreign exception"))
      "invalid" -> Outcome.completed(request, self())
      "park" -> receive do {:foundation_release, value} -> Outcome.completed(request, value) after 10_000 -> exit(:fixture_barrier_expired) end
      _ -> Outcome.completed(request, request.operation.payload)
    end
  end
  def disconnect(peer) do
    send(peer.test, {:foundation_disconnect, peer.id})
    :ok
  end
end
