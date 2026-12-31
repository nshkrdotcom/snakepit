defmodule Snakepit.Core.OperationRef do
  @moduledoc "One semantic operation/interface pair. Data, not a grant. A deployment may support several pairs for one operation."
  alias Snakepit.Core.Contract
  @type t :: %{required(String.t()) => String.t()}
  def new(operation_id, interface_hash),
    do: %{"operation_id" => operation_id, "interface_hash" => interface_hash}

  def valid?(%{"operation_id" => op, "interface_hash" => iface} = pair) when map_size(pair) == 2,
    do: Contract.id?(op) and is_binary(iface) and Regex.match?(~r/\A[0-9a-f]{64}\z/, iface)

  def valid?(_), do: false

  def valid_set?(pairs) when is_list(pairs),
    do:
      length(pairs) <= 4096 and Enum.all?(pairs, &valid?/1) and
        length(Enum.uniq(pairs)) == length(pairs)

  def valid_set?(_), do: false

  def supported?(pairs, pair) when is_list(pairs),
    do: valid_set?(pairs) and valid?(pair) and pair in pairs

  def supported?(_, _), do: false
end
