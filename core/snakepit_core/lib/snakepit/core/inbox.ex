defmodule Snakepit.Core.Inbox do
  @moduledoc false

  # Cell policy is shared by independent Endpoint and Pool effect owners. All
  # actor liveness, tables, aliases, monitors and clocks are shell observations.
  # A dead sender may be replaced using the same one-use wake; a live sender
  # retains the cell. Neither a stray wake nor a replacement creates another
  # wake for that cell generation.
  def slots(count, first)
      when is_integer(count) and count > 0 and is_integer(first) and first in 0..(count - 1)//1,
      do: Enum.map(0..(count - 1)//1, &rem(first + &1, count))

  def claim({wake, owner}, owner_alive?, sender, message) when is_boolean(owner_alive?) do
    if is_nil(owner) or not owner_alive?, do: {:replace, {wake, sender}, message}, else: :busy
  end

  def claim(_, _, _, _), do: :unavailable

  def owns?({wake, _}, wake), do: true
  def owns?(_, _), do: false
end
