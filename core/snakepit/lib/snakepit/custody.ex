defmodule Snakepit.Custody do
  @moduledoc """
  Asynchronous physical custody port for the serial guest. Tokens are local
  effect identities. Acceptance is separate from completion and cleanup proof.
  Adapter state, native tickets and recovery records never enter guest policy.
  """
  alias Snakepit.Core.Error
  @type token :: reference()
  @type deadline :: integer()
  @type state :: term()
  @type identity :: map() | nil
  @type stream :: %{next: non_neg_integer(), ack: non_neg_integer(), evidence: map()}
  @type facts :: %{
          identity: map(),
          freshness: :authoritative | :stale,
          containment_actual: atom() | nil,
          phase: atom(),
          os_pid: pos_integer() | nil,
          cleanup: term(),
          stdin: map(),
          stdout: stream() | nil,
          stderr: stream() | nil,
          lease: map() | nil,
          root_exit: term(),
          final: map() | nil,
          event_seq: non_neg_integer(),
          attached?: boolean(),
          startup_operation: term(),
          retained_bytes: non_neg_integer()
        }
  @type failure :: %{
          reason: Error.t(),
          effect: :not_applied | :possible | :applied,
          pending: [token()],
          identity: identity()
        }
  @type command ::
          :monitor
          | :status
          | :cancel
          | :kill
          | :close_stdin
          | {:ack_monitor, reference(), non_neg_integer()}
          | {:demonitor, reference()}
          | {:read, :stdout | :stderr, non_neg_integer(), pos_integer()}
          | {:ack, :stdout | :stderr, non_neg_integer()}
          | {:write, binary(), non_neg_integer(), binary()}
          | {:await_write, binary()}
          | {:write_status, binary()}
          | {:renew, pos_integer()}
          | {:wait, :final}
          | {:retire, map()}
  @type event ::
          {:accepted, token()}
          | {:acquired, token(), facts()}
          | {:result, token(), atom(), term()}
          | {:failed, token(), failure()}
          | {:lost, failure()}
          | {:retired, token(), map()}
          | {:observation, reference(), non_neg_integer(), facts()}
  @type transition :: {state(), [event()]}
  @callback begin(map(), binary(), deadline(), token()) :: transition()
  @callback command(state(), token(), command(), deadline(), term()) :: transition()
  @callback message(state(), term()) :: :unmatched | transition()
  @callback terminate(state()) :: :ok

  @doc false
  def failure(error, effect, pending, identity) do
    reason =
      case error do
        %Error{} = value -> value
        code when is_atom(code) -> Error.new(code)
        _ -> Error.new(:custody_failed)
      end

    %{reason: reason, effect: effect, pending: pending, identity: identity}
  end

  @doc "Commit a locally validated provider record while retaining its exact original evidence."
  def seal_identity(identity, provider, record) when is_map(identity) and is_map(record) do
    true = Snakepit.Core.Contract.id?(provider) and record["provider"] == provider
    bytes = Snakepit.Core.Frame.canonical_map_payload(record)

    digest =
      :crypto.hash(:sha256, ["snakepit-custody/1", <<0, byte_size(bytes)::32>>, bytes])
      |> Base.encode16(case: :lower)

    Map.merge(identity, %{
      original_identity: record,
      canonical_identity: bytes,
      custody_ref: %{"provider" => provider, "identity_sha256" => digest}
    })
  end

  @doc "Verify a provider's neutral immutable commitment without interpreting its record."
  def committed?(%{
        custody_ref: %{"provider" => provider} = reference,
        original_identity: record,
        canonical_identity: bytes
      })
      when is_map(record) and is_binary(bytes) do
    sealed = seal_identity(%{}, provider, record)
    reference == sealed.custody_ref and bytes == sealed.canonical_identity
  rescue
    _ -> false
  end

  def committed?(_), do: false
end
