defmodule Snakepit.Bootstrap do
  @moduledoc false
  @doc "One canonical private application record, carried opaquely by the native owner."
  def encode(client_id, <<_::256>> = secret, fields \\ %{}) do
    local = Map.get(fields, :local_bootstrap)
    true = is_nil(local) or (is_binary(local) and byte_size(local) == 80)

    record = %{
      "version" => 1,
      "client_id" => client_id,
      "launch_secret" => Base.encode16(secret, case: :lower),
      "local_bootstrap" => if(local, do: Base.encode16(local, case: :lower)),
      "carrier" => Map.get(fields, :carrier)
    }

    # Sort recursively so Python and Rust validate the identical canonical bytes.
    bytes = record |> canonical() |> IO.iodata_to_binary()
    true = byte_size(bytes) <= 4096
    bytes
  end

  defp canonical(map) when is_map(map),
    do: [
      "{",
      map
      |> Enum.sort()
      |> Enum.map(fn {k, v} -> [:json.encode(k), ":", canonical(v)] end)
      |> Enum.intersperse(","),
      "}"
    ]

  defp canonical(nil), do: "null"
  defp canonical(value), do: :json.encode(value)
end
