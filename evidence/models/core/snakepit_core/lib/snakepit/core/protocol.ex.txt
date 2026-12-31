defmodule Snakepit.Core.Protocol do
  @moduledoc """
  Internal design contract for a binding that owns session framing. Each
  protocol chooses its own state and wire format. The driver serializes
  events for one session and discards completions from retired epochs.
  Protocol outputs request effects. Only the endpoint settles an Attempt.
  Existing library-owned protocols can retain their own engines.
  """
  alias Snakepit.Core.{Error, Outcome, Request}

  @type event ::
          Snakepit.Core.Session.event()
          | {:admitted, Request.t()}
          | {:bytes, binary()}
          | {:written, non_neg_integer()}
          | {:credit, non_neg_integer()}
          | {:elapsed_ms, non_neg_integer()}
          | :revoke
          | :gap
          | :eof
  @type action ::
          Snakepit.Core.Session.effect()
          | {:write, iodata()}
          | {:read, pos_integer()}
          | {:reply, Outcome.t()}
          | {:fail, :not_dispatched | :possibly_dispatched, Error.t()}
          | :close
  @callback step(state :: term(), event()) :: {term(), [action()]}
end
