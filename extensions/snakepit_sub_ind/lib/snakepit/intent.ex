defmodule Snakepit.Managed.Intent do
  @moduledoc """
  An exclusive recovery record per operator-owned slot on a private persistent volume.
  The same directory and single administrative writer must survive controller restarts.
  A partial record fences the slot until an operator resolves the original custody.
  """
  def reserve(path, intent) do
    bytes = JSON.encode!(intent)

    with true <- byte_size(bytes) <= 524_288,
         {:ok, file} <- File.open(path, [:write, :binary, :exclusive, :raw]) do
      try do
        with :ok <- File.chmod(path, 0o600), :ok <- :file.write(file, bytes), do: :file.sync(file)
      after
        :file.close(file)
      end
    else
      false -> {:error, :intent_too_large}
      error -> error
    end
  end

  def load(path) do
    with {:ok, %{type: :regular, size: n}} when n in 1..524_288 <- File.lstat(path),
         {:ok, bytes} <- File.read(path),
         {:ok, record} <- decode(bytes) do
      {:ok, record}
    else
      _ -> {:error, :unverified_intent}
    end
  end

  # One writer appends a synced proof before forget. A partial write fences
  # the slot. Recovery still requires the matching native terminal record.
  def confirm(path, session, scope) do
    label = Atom.to_string(scope)

    case load(path) do
      {:ok, %{"anchor" => %{"session_id" => ^session}, "containment" => ^label} = record} ->
        if record["confirmed"] == label do
          :ok
        else
          File.write(path, ["\n", JSON.encode!(label)], [:append, :sync])
        end

      _ ->
        {:error, :unverified_intent}
    end
  end

  defp decode(bytes) do
    case :binary.split(bytes, "\n") do
      [data] ->
        JSON.decode(data)

      [data, confirmation] ->
        with {:ok, record} <- JSON.decode(data),
             {:ok, scope} when scope in ["group", "strong"] <- JSON.decode(confirmation),
             do: {:ok, Map.put(record, "confirmed", scope)}
    end
  end

  def discard_unstarted(path, expected) do
    case load(path) do
      {:ok, ^expected} when not is_map_key(expected, "confirmed") -> File.rm(path)
      _ -> {:error, :unverified_intent}
    end
  end

  def retire(path, session) do
    case load(path) do
      {:ok,
       %{"anchor" => %{"session_id" => ^session}, "confirmed" => label, "containment" => label}} ->
        File.rm(path)

      _ ->
        {:error, :unverified_intent}
    end
  end
end
