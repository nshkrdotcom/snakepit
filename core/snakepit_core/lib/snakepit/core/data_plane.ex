defmodule Snakepit.Core.DataPlane do
  @moduledoc """
  Optional representation contracts (design skeleton, no transfer implementation).
  Core.Value remains the bounded portable copied control-plane representation.
  A native-local term is not a Value or a serializable resource descriptor.
  A transfer profile must establish format, bounds, locality, authority, lifetime,
  synchronization, release and settlement independently. No implicit copying,
  materialization, migration or cross-profile fallback.
  """
  defmodule LocalResource do
    @moduledoc "Host-local only; never encode with Core.Value or send to another authority."
    @enforce_keys [:domain, :epoch, :type_id, :token, :owner_lane, :release]
    defstruct @enforce_keys
  end
  defmodule TransferSpec do
    @moduledoc "Proposed profile shape, not negotiated support or a transfer receipt."
    @enforce_keys [:semantic_type, :format, :maximum_bytes, :locality, :ownership,
                   :synchronization, :release, :on_owner_loss]
    defstruct @enforce_keys
  end
end
