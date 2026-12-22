defmodule Snakepit.Core.Framing do
  @moduledoc """
  Optional length-prefixed stream codec. The owner bounds reads, drains
  complete frames before reading again and rejects a partial frame at EOF.
  OTP packet-4 ports already apply framing and must bypass this codec.
  """
  def encode(payload, limit)
      when is_binary(payload) and is_integer(limit) and
             byte_size(payload) > 0 and byte_size(payload) <= limit and limit <= 0xFFFFFFFF,
      do: {:ok, [<<byte_size(payload)::32>>, payload]}

  def encode(_, _), do: {:error, :invalid_frame}

  def next(buffer, limit)
      when is_binary(buffer) and is_integer(limit) and limit in 1..0xFFFFFFFF do
    case buffer do
      <<n::32, _::binary>> when n == 0 or n > limit -> {:error, :invalid_frame}
      <<n::32, frame::binary-size(n), rest::binary>> -> {:ok, frame, rest}
      _ -> :more
    end
  end
end
