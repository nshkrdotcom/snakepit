defmodule Snakepit.GRPC.Config do
  @moduledoc false
  alias Snakepit.Core.{Contract, Error}
  alias Snakepit.GRPC.Codec

  @keys [
    :endpoint,
    :worker_id,
    :token_file,
    :tls,
    :insecure_loopback,
    :connect_timeout_ms,
    :session_ttl_ms,
    :max_frame_bytes
  ]

  def validate(options), do: validate(options, Application.fetch_env(:grpc, :max_message_length))

  @doc false
  def validate(options, host_limit) when is_list(options) do
    if Keyword.keyword?(options) and Enum.uniq(Keyword.keys(options)) == Keyword.keys(options),
      do: validate(Map.new(options), host_limit),
      else: invalid()
  end

  def validate(options, host_limit) when is_map(options) do
    config =
      Map.merge(
        %{
          insecure_loopback: false,
          tls: nil,
          connect_timeout_ms: 5000,
          session_ttl_ms: 30_000,
          max_frame_bytes: Codec.maximum()
        },
        options
      )

    with true <- Enum.all?(Map.keys(config), &(&1 in @keys)),
         true <- Contract.id?(config[:worker_id]),
         true <- is_binary(config[:token_file]) and byte_size(config.token_file) > 0,
         {:ok, host} <- endpoint(config[:endpoint]),
         true <- bounded_integer?(config.connect_timeout_ms, 1, 30_000),
         true <- bounded_integer?(config.session_ttl_ms, 300, 300_000),
         true <- bounded_integer?(config.max_frame_bytes, 4096, Codec.maximum()),
         :ok <- transport_limit(config.max_frame_bytes, host_limit),
         {:ok, tls} <- tls(config, host) do
      {:ok, Map.put(config, :tls, tls)}
    else
      {:error, %Error{}} = error -> error
      _ -> invalid()
    end
  end

  def validate(_, _), do: invalid()

  def transport_limit(maximum),
    do: transport_limit(maximum, Application.fetch_env(:grpc, :max_message_length))

  defp transport_limit(maximum, host_limit) do
    # grpc 1.1's prefix check is host-wide, not a channel option. A larger
    # explicit host budget can support other clients; this profile's own 8 MiB
    # check then occurs after that driver buffer and before JSON decoding.
    case host_limit do
      {:ok, limit} when is_integer(limit) and limit >= maximum - 5 and limit <= 67_108_864 ->
        :ok

      _ ->
        {:error,
         Error.new(
           :transport_limit_required,
           "Configure :grpc, :max_message_length explicitly between the channel limit minus five and 67108864; recommended 8388603"
         )}
    end
  end

  def credentials(config) do
    case File.open(config.token_file, [:read, :binary]) do
      {:ok, file} ->
        data = IO.binread(file, 4098)
        File.close(file)

        if is_binary(data) do
          authorization(data)
        else
          credential_error()
        end

      _ ->
        credential_error()
    end
  rescue
    _ -> credential_error()
  end

  defp authorization(data) do
    token = String.trim_trailing(data, "\n") |> String.trim_trailing("\r")

    if byte_size(token) in 1..4096 and
         Enum.all?(:binary.bin_to_list(token), &(&1 in 33..126)) do
      {:ok, %{"authorization" => "Bearer " <> token}}
    else
      credential_error()
    end
  end

  def connect_options(config) do
    options = [
      adapter: GRPC.Client.Adapters.Mint,
      adapter_opts: [retry: 0, transport_opts: [timeout: config.connect_timeout_ms]],
      connect_timeout: config.connect_timeout_ms,
      accepted_compressors: [],
      pool: %{size: 1, max_overflow: 0, max_streams: 4, health_check_enabled: false}
    ]

    if config.insecure_loopback,
      do: options,
      else:
        Keyword.put(
          options,
          :cred,
          GRPC.Credential.new(ssl: [verify: :verify_peer] ++ config.tls)
        )
  end

  defp endpoint(value) when is_binary(value) do
    # Only host:port is part of this profile. Discovery, DNS-based service
    # configs and arbitrary URI schemes are not additional authority selectors.
    case URI.parse("//" <> value) do
      %URI{host: host, port: port, path: path, userinfo: nil, query: nil, fragment: nil}
      when is_binary(host) and is_integer(port) and port in 1..65_535 and path in [nil, ""] ->
        if host != "" and not String.contains?(host, [" ", "\t", "\r", "\n"]),
          do: {:ok, host},
          else: invalid()

      _ ->
        invalid()
    end
  rescue
    _ -> invalid()
  end

  defp endpoint(_), do: invalid()

  defp tls(%{insecure_loopback: true, tls: nil}, host) when host in ["127.0.0.1", "::1"],
    do: {:ok, nil}

  defp tls(%{insecure_loopback: false, tls: options}, _host) when is_list(options) do
    valid =
      Keyword.keyword?(options) and Enum.uniq(Keyword.keys(options)) == Keyword.keys(options) and
        Enum.all?(Keyword.keys(options), &(&1 in [:cacertfile, :certfile, :keyfile])) and
        is_binary(options[:cacertfile]) and options[:cacertfile] != "" and
        Enum.all?(options, fn {_key, path} -> is_binary(path) and path != "" end) and
        Keyword.has_key?(options, :certfile) == Keyword.has_key?(options, :keyfile)

    if valid, do: {:ok, options}, else: invalid()
  end

  defp tls(_, _), do: invalid()

  defp bounded_integer?(value, low, high),
    do: is_integer(value) and value >= low and value <= high

  defp credential_error,
    do: {:error, Error.new(:invalid_credentials, "Cannot read a bounded bearer token")}

  defp invalid,
    do:
      {:error,
       Error.new(
         :invalid_binding_config,
         "Use a worker ID, host:port, token file, verified TLS and bounded limits; insecure mode is literal loopback only"
       )}
end
