defmodule Snakepit.Managed.Intent do
  @moduledoc """
  Exclusive recovery evidence in an operator-owned private directory. Exact
  START bytes precede prepare; synced terminal proof precedes local handle forget.
  Partial or invalid records remain fenced and are never silently discarded.
  """
  alias SubInd.Contract.{Handle, RecoveryAnchor}
  @cap 524_288
  @keys ~w(anchor raw claim ttl containment deployment release)

  def reserve(path, intent) do
    with {:ok, _} <- anchor(intent),
         false <- Map.has_key?(intent, "confirmed"),
         bytes <- JSON.encode!(intent),
         true <- byte_size(bytes) + 9 <= @cap,
         {:ok, file} <- File.open(path, [:write, :binary, :exclusive, :raw]) do
      try do
        with :ok <- File.chmod(path, 0o600), :ok <- :file.write(file, bytes), do: :file.sync(file)
      after
        :file.close(file)
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :unverified_intent}
    end
  end

  def load(path) do
    with {:ok, %{type: :regular, size: size}} when size in 1..@cap <- File.lstat(path),
         {:ok, file} <- File.open(path, [:read, :binary, :raw]) do
      try do
        with {:ok, bytes} when byte_size(bytes) == size <- :file.read(file, @cap + 1),
             {:ok, record} when is_map(record) and not is_struct(record) <- decode(bytes) do
          {:ok, record}
        else
          _ -> {:error, :unverified_intent}
        end
      after
        :file.close(file)
      end
    else
      _ -> {:error, :unverified_intent}
    end
  end

  def confirm(path, session, scope) when scope in [:group, :strong] do
    label = Atom.to_string(scope)

    case load(path) do
      {:ok, %{"anchor" => %{"session_id" => ^session}, "containment" => ^label} = record} ->
        case Map.fetch(record, "confirmed") do
          {:ok, ^label} ->
            :ok

          :error ->
            append_confirmation(path, label)

          _ ->
            {:error, :unverified_intent}
        end

      _ ->
        {:error, :unverified_intent}
    end
  end

  def confirm(_, _, _), do: {:error, :unverified_intent}

  defp append_confirmation(path, label) do
    suffix = ["\n", JSON.encode!(label)]

    with {:ok, %{type: :regular, size: size}} <- File.lstat(path),
         true <- size + IO.iodata_length(suffix) <= @cap do
      File.write(path, suffix, [:append, :sync])
    else
      _ -> {:error, :unverified_intent}
    end
  end

  defp decode(bytes) do
    case :binary.split(bytes, "\n", [:global]) do
      [data] ->
        initial(data)

      [data, proof] ->
        with {:ok, record} <- initial(data),
             {:ok, scope} <- json(proof),
             true <- scope == record["containment"] and scope in ["group", "strong"] do
          {:ok, Map.put(record, "confirmed", scope)}
        else
          _ -> {:error, :unverified_intent}
        end

      _ ->
        {:error, :unverified_intent}
    end
  end

  defp initial(data) do
    with {:ok, record} when is_map(record) <- json(data),
         true <- Enum.sort(Map.keys(record)) == Enum.sort(@keys),
         {:ok, _} <- anchor(record) do
      {:ok, record}
    else
      _ -> {:error, :unverified_intent}
    end
  end

  defp json(bytes) do
    {value, _, ""} =
      :json.decode(bytes, nil, %{
        null: nil,
        object_start: fn _ -> %{} end,
        object_push: fn key, value, map ->
          false = Map.has_key?(map, key)
          Map.put(map, key, value)
        end,
        object_finish: fn map, state -> {map, state} end
      })

    {:ok, value}
  rescue
    _ in [ArgumentError, MatchError, ErlangError] -> {:error, :unverified_intent}
  end

  @doc false
  def anchor(record) when is_map(record) do
    allowed = if Map.has_key?(record, "confirmed"), do: ["confirmed" | @keys], else: @keys

    with true <- Enum.sort(Map.keys(record)) == Enum.sort(allowed),
         %{} = map <- record["anchor"],
         true <- record["containment"] in ["group", "strong"],
         true <-
           not Map.has_key?(record, "confirmed") or record["confirmed"] == record["containment"],
         true <- Enum.all?([record["deployment"], record["release"]], &digest?/1),
         true <- id?(record["claim"]),
         {:ok, bytes} <- Base.decode64(record["raw"]),
         true <- Base.encode64(bytes) == record["raw"] do
      anchor = %RecoveryAnchor{
        handle: %Handle{
          namespace: raw(map["namespace_id"]),
          id: raw(map["session_id"]),
          incarnation: raw(map["generation"]),
          host: map["host_id"],
          mode:
            if(map["profile_id"] == "local-explicit",
              do: :local_independent,
              else: :remote_independent
            )
        },
        operation_id: raw(map["operation_id"]),
        digest: map["intent_sha256"],
        artifact: map["artifact_sha256"],
        profile_id: map["profile_id"],
        profile_sha256: map["profile_sha256"],
        bytes: map["retained_bytes"],
        claim_ms: map["claim_ms"],
        lease_ms: record["ttl"]
      }

      if RecoveryAnchor.portable(anchor) == map and RecoveryAnchor.matches?(anchor, bytes),
        do: {:ok, anchor},
        else: {:error, :unverified_intent}
    else
      _ -> {:error, :unverified_intent}
    end
  rescue
    _ in [ArgumentError, FunctionClauseError, MatchError] -> {:error, :unverified_intent}
  end

  def anchor(_), do: {:error, :unverified_intent}

  defp raw(value) do
    true = id?(value)
    Base.decode16!(value, case: :lower)
  end

  defp id?(value),
    do:
      is_binary(value) and value != String.duplicate("0", 32) and
        Regex.match?(~r/\A[0-9a-f]{32}\z/, value)

  defp digest?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  # Sub validates the row against its original anchor. Compare that original
  # with our intent before selecting any reconnect or retirement effect.
  def recovery(
        %{"anchor" => anchor, "ttl" => lease, "containment" => scope} = saved,
        %{
          "anchor" => anchor,
          "lease_ms" => lease,
          "record" => row,
          "attachment_epoch" => epoch,
          "attach_id" => claim
        }
      ) do
    case row do
      %{"locked" => true} when is_binary(epoch) and is_binary(claim) ->
        {:reconnect, String.to_integer(epoch)}

      %{"locked" => false, "phase" => "settled", "scope" => ^scope}
      when is_nil(epoch) and is_nil(claim) ->
        :settled

      %{"locked" => false, "phase" => "never_started"}
      when is_nil(epoch) and is_nil(claim) and not is_map_key(saved, "confirmed") ->
        :never_started

      _ ->
        {:error, :unverified_intent}
    end
  end

  def recovery(_, _), do: {:error, :unverified_intent}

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
