defmodule Snakepit.Contract.Route do
  @moduledoc "A location plus its owning pool and worker incarnations."
  @enforce_keys [:authority, :pool, :epoch, :slot, :generation]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          authority: binary(),
          pool: binary(),
          epoch: binary(),
          slot: binary(),
          generation: binary()
        }
end

defmodule Snakepit.Contract.Scope do
  @moduledoc "A strict scope. Its first admission chooses a single worker incarnation."
  @enforce_keys [:id, :authority, :pool, :epoch]
  defstruct @enforce_keys
  @type t :: %__MODULE__{id: binary(), authority: binary(), pool: binary(), epoch: binary()}
end

defmodule Snakepit.Contract.Handle do
  @moduledoc "An opaque guest resource. Its route and scope are validated at the owner."
  @enforce_keys [:route, :scope_id, :id, :kind]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          route: Snakepit.Contract.Route.t(),
          scope_id: binary(),
          id: binary(),
          kind: binary()
        }
end

defmodule Snakepit.Contract.Operation do
  @moduledoc "A versioned, adapter-owned operation over the inert value algebra."
  @enforce_keys [:dialect, :version, :opcode, :payload]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          dialect: binary(),
          version: pos_integer(),
          opcode: binary(),
          payload: Snakepit.Value.t()
        }
end

defmodule Snakepit.Contract.Request do
  @moduledoc "One submission. deadline_ms belongs to the receiving local BEAM's monotonic clock."
  @enforce_keys [:id, :operation, :deadline_ms]
  defstruct [:id, :scope, :operation, :deadline_ms, bytes: 0, requires: []]

  @type t :: %__MODULE__{
          id: binary(),
          scope: Snakepit.Contract.Scope.t() | nil,
          operation: Snakepit.Contract.Operation.t(),
          deadline_ms: integer(),
          bytes: non_neg_integer(),
          requires: [binary()]
        }
end

defmodule Snakepit.Contract.Ticket do
  @moduledoc """
  Owner-local acceptance ticket. Its server PID and pool epoch fence a coordinator
  incarnation. The owner creates the reply alias before asking for admission, so
  a result arriving before the acceptance acknowledgment can still be received.
  The request's original absolute deadline applies to admission and awaiting.
  A ticket is neither a transferable scope nor a wire value.
  """
  @enforce_keys [:server, :owner, :request_id, :pool_epoch, :deadline_ms, :reply_alias]
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{
            server: pid(),
            owner: pid(),
            request_id: binary(),
            pool_epoch: binary(),
            deadline_ms: integer(),
            reply_alias: reference()
          }
end

defmodule Snakepit.Contract.Error do
  @moduledoc "Stable error category with bounded diagnostic context."
  @enforce_keys [:code, :message]
  defstruct [:code, :message, details: %{}]

  @type t :: %__MODULE__{
          code: atom(),
          message: binary(),
          details: %{optional(binary()) => Snakepit.Value.t()}
        }

  def new(code) when is_atom(code), do: %__MODULE__{code: code, message: Atom.to_string(code)}

  @doc "Guest diagnostic codes are mapped from a fixed allowlist. Diagnostics carry data, never capabilities."
  def valid_guest?(%__MODULE__{} = err, opts \\ []) do
    err.code in [
      :guest_error,
      :invalid_operation,
      :unsupported_capability,
      :invalid_value,
      :callback_error,
      :scope_closed,
      :stale_handle
    ] and
      is_binary(err.message) and is_map(err.details) and not is_struct(err.details) and
      Snakepit.Value.validate(%{"message" => err.message, "details" => err.details}, opts) == :ok and
      Snakepit.Value.handles(err.details) == []
  end
end

defmodule Snakepit.Contract.Outcome do
  @moduledoc "Completed guest result/failure, definite rejection, or possible execution."
  @enforce_keys [:status]
  defstruct [:status, :value, :error]

  @type t :: %__MODULE__{
          status: :completed | :rejected | :unknown,
          value: Snakepit.Value.t(),
          error: Snakepit.Contract.Error.t() | nil
        }

  def failure(status, code),
    do: %__MODULE__{status: status, error: Snakepit.Contract.Error.new(code)}
end

defmodule Snakepit.Contract.Limits do
  @moduledoc "Local resource ceilings. The transport also enforces its negotiated frame limit."
  defstruct max_workers: 8,
            max_pending: 32,
            max_pending_bytes: 1_048_576,
            max_request_bytes: 1_048_576,
            max_scopes: 128,
            max_depth: 32,
            max_items: 1024

  @type t :: %__MODULE__{
          max_workers: pos_integer(),
          max_pending: non_neg_integer(),
          max_pending_bytes: non_neg_integer(),
          max_request_bytes: pos_integer(),
          max_scopes: non_neg_integer(),
          max_depth: non_neg_integer(),
          max_items: pos_integer()
        }

  @spec valid?(term()) :: boolean()
  def valid?(%__MODULE__{} = l) do
    positive = [l.max_workers, l.max_request_bytes, l.max_items]
    nonnegative = [l.max_pending, l.max_pending_bytes, l.max_scopes, l.max_depth]

    Enum.all?(positive, &(is_integer(&1) and &1 > 0)) and
      Enum.all?(nonnegative, &(is_integer(&1) and &1 >= 0)) and
      l.max_depth <= 32 and l.max_items <= 1024 and l.max_request_bytes <= 1_048_576
  end

  def valid?(_), do: false
end

defmodule Snakepit.Contract do
  @moduledoc "Shared execution protocol version and bounded identity validation."
  alias Snakepit.Contract.{Route, Scope}

  @spec version() :: pos_integer()
  def version, do: 1
  def id?(value) when is_binary(value) and byte_size(value) in 1..256, do: String.valid?(value)
  def id?(_value), do: false

  def route?(%Route{} = route),
    do:
      Enum.all?([route.authority, route.pool, route.epoch, route.slot, route.generation], &id?/1)

  def route?(_), do: false

  def scope?(%Scope{} = scope),
    do: Enum.all?([scope.authority, scope.pool, scope.epoch, scope.id], &id?/1)

  def scope?(_), do: false
end
