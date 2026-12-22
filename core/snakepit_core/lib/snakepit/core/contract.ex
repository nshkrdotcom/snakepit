defmodule Snakepit.Core.Contract do
  @moduledoc false
  alias Snakepit.Core.Error
  def id?(value), do: is_binary(value) and byte_size(value) in 1..256 and String.valid?(value)
  def error(code, message), do: {:error, Error.new(code, message)}
  def fields(map, names), do: Enum.all?(names, &id?(Map.get(map, &1)))
end
