defmodule Snakepit.Core.OperationRef do
  @moduledoc "One semantic operation/interface pair. Data, not a grant. A deployment may support several pairs for one operation."
  alias Snakepit.Core.Contract
  @type t :: %{required(String.t()) => String.t()}
  def new(operation_id, interface_id),
    do: %{"operation_id" => operation_id, "interface_id" => interface_id}

  def valid?(%{"operation_id" => op, "interface_id" => iface} = pair) when map_size(pair) == 2,
    do: Contract.id?(op) and Contract.id?(iface)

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
