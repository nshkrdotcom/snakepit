defmodule Snakepit.Carrier.TLS do
  @moduledoc "One finite TLS 1.3 mutual-authenticated application conversation on an approved numeric route."
  @behaviour Snakepit.Carrier
  @alpn "snakepit-guest/4"
  @keys ~w(role bind_address advertised_host endpoint_host port peer_name credential_ref trust_ref connect_timeout_ms handshake_timeout_ms)a
  @maximum 8_388_608

  def valid_spec?(spec) when is_map(spec) do
    Enum.sort(Map.keys(spec)) == Enum.sort(@keys) and spec.role in [:accept, :dial] and
      Enum.all?(
        [spec.peer_name, spec.credential_ref, spec.trust_ref],
        &Snakepit.Core.Contract.id?/1
      ) and
      Enum.all?(
        [spec.connect_timeout_ms, spec.handshake_timeout_ms],
        &(is_integer(&1) and &1 in 1..10_000)
      ) and
      is_integer(spec.port) and
      case spec.role do
        :accept ->
          spec.port in 0..65535 and is_nil(spec.endpoint_host) and
            match?({:ok, _, _}, numeric(spec.bind_address, true)) and
            match?({:ok, _, _}, numeric(spec.advertised_host))

        :dial ->
          spec.port in 1..65535 and is_nil(spec.bind_address) and is_nil(spec.advertised_host) and
            match?({:ok, _, _}, numeric(spec.endpoint_host))
      end
  end

  def valid_spec?(_), do: false

  @doc "Strict numeric route parsing; peer_name is never passed to a resolver."
  def numeric(text, bind \\ false)

  def numeric(text, bind) when is_binary(text) and byte_size(text) in 1..39 do
    with true <- not String.contains?(text, ["%", "[", "]", " "]),
         true <- numeric_spelling?(text),
         {:ok, address} <- :inet.parse_strict_address(String.to_charlist(text)),
         true <- bind or not forbidden_address?(address) do
      canonical =
        if tuple_size(address) == 4,
          do: address |> Tuple.to_list() |> Enum.join("."),
          else:
            address
            |> Tuple.to_list()
            |> Enum.map_join(
              ":",
              &(Integer.to_string(&1, 16) |> String.downcase() |> String.pad_leading(4, "0"))
            )

      {:ok, address, canonical}
    else
      _ -> {:error, :numeric_address_required}
    end
  end

  def numeric(_, _), do: {:error, :numeric_address_required}

  defp numeric_spelling?(text) do
    if String.contains?(text, ":"),
      do: Regex.match?(~r/\A[0-9A-Fa-f:]+\z/, text),
      else:
        Enum.all?(String.split(text, "."), fn part ->
          case Integer.parse(part) do
            {value, ""} -> value in 0..255 and Integer.to_string(value) == part
            _ -> false
          end
        end) and length(String.split(text, ".")) == 4
  end

  defp forbidden_address?({0, 0, 0, 0}), do: true
  defp forbidden_address?({a, _, _, _}) when a in 224..239, do: true
  defp forbidden_address?({0, 0, 0, 0, 0, 0, 0, 0}), do: true
  defp forbidden_address?({a, _, _, _, _, _, _, _}) when a in 0xFF00..0xFFFF, do: true
  defp forbidden_address?(_), do: false
  defp now, do: System.monotonic_time(:millisecond)
  defp left(end_at), do: max(0, end_at - now())

  @impl true
  def open(spec, context) do
    with true <- valid_spec?(spec) and context.deadline > now(),
         {:ok, options} <- credentials(spec, context),
         {:ok, listener, bootstrap} <- reserve(spec, options, context.deadline) do
      owner = Map.get(context, :recipient, self())
      ref = make_ref()
      gate = :atomics.new(1, signed: false)

      {worker, monitor} =
        spawn_monitor(fn -> await_transfer(owner, ref, gate, spec, options, context.deadline) end)

      transfer = if listener, do: :ssl.controlling_process(listener, worker), else: :ok

      if transfer == :ok do
        send(worker, {:reserved, ref, listener})

        {:ok,
         %{
           owner: worker,
           ref: ref,
           monitor: monitor,
           gate: gate,
           deadline: context.deadline,
           bound: false,
           body_limit: 32_768
         }, {:inherited_bootstrap, %{carrier: bootstrap}}}
      else
        if listener, do: :ssl.close(listener, 0)
        send(worker, :close)

        receive do
          {:DOWN, ^monitor, :process, ^worker, _} -> :ok
        end

        {:error, :tls_reservation_failed}
      end
    else
      false -> {:error, :tls_configuration_failed}
      {:error, _} = error -> error
    end
  end

  defp credentials(spec, context) do
    profiles = Map.get(context, :transport_config, %{})

    with %{certfile: cert, keyfile: key} <- get_in(profiles, [:credentials, spec.credential_ref]),
         %{cacertfile: roots} <- get_in(profiles, [:trust, spec.trust_ref]),
         true <-
           Enum.all?(
             [cert, key, roots],
             &(is_binary(&1) and Path.type(&1) == :absolute and File.regular?(&1))
           ) do
      common = [
        certfile: String.to_charlist(cert),
        keyfile: String.to_charlist(key),
        cacertfile: String.to_charlist(roots),
        verify: :verify_peer,
        versions: [:"tlsv1.3"],
        active: false,
        mode: :binary,
        packet: 4,
        packet_size: 32_768,
        session_tickets: :disabled,
        max_handshake_size: 262_144,
        depth: 16,
        log_level: :none
      ]

      {:ok,
       common ++
         if(spec.role == :accept,
           do: [fail_if_no_peer_cert: true, alpn_preferred_protocols: [@alpn]],
           else: [alpn_advertised_protocols: [@alpn]]
         )}
    else
      _ -> {:error, :unapproved_tls_profile}
    end
  end

  defp reserve(%{role: :accept} = spec, options, end_at) do
    with {:ok, address, _} <- numeric(spec.bind_address, true),
         {:ok, _, advertised} <- numeric(spec.advertised_host),
         true <- left(end_at) > 0,
         {:ok, listener} <-
           :ssl.listen(spec.port, [{:ip, address}, {:reuseaddr, false}, {:backlog, 4} | options]) do
      case :ssl.sockname(listener) do
        {:ok, {_, port}} ->
          if left(end_at) > 0 do
            {:ok, listener,
             %{"kind" => "tls", "role" => "dial", "endpoint_host" => advertised, "port" => port}}
          else
            :ssl.close(listener, 0)
            {:error, :tls_listen_expired}
          end

        _ ->
          :ssl.close(listener, 0)
          {:error, :tls_listen_failed}
      end
    else
      _ -> {:error, :tls_listen_failed}
    end
  end

  defp reserve(%{role: :dial}, _, _), do: {:ok, nil, nil}

  @impl true
  def bind(%{bound: false} = state, peer) when is_map(peer) do
    if (is_nil(peer[:custody_ref]) and peer[:attached] == true) or
         (Snakepit.Core.GuestMessage.custody_ref?(peer[:custody_ref]) and
            not is_nil(peer[:custody_ref])) do
      send(state.owner, {:bind, state.ref, peer})
      {:ok, %{state | bound: true}, %{custody_ref: peer[:custody_ref], route: :mutual_tls}}
    else
      {:error, :invalid_acquired_peer}
    end
  end

  def bind(_, _), do: {:error, :carrier_already_bound}

  @impl true
  def send_frame(%{bound: true} = state, <<length::32, payload::binary>> = frame)
      when length in 5..@maximum and byte_size(payload) == length do
    limit = Map.get(state, :body_limit, 32_768)

    cond do
      not is_integer(limit) or limit not in 5..@maximum or length > limit ->
        {:lost, state}

      now() >= state.deadline or not Process.alive?(state.owner) ->
        {:lost, state}

      :atomics.compare_exchange(state.gate, 1, 0, 1) != :ok ->
        {:busy, state}

      true ->
        send(state.owner, {:send, state.ref, frame, state.deadline, limit})
        {:accepted, state}
    end
  end

  def send_frame(state, _), do: {:lost, state}
  @impl true
  def handle_info(%{ref: ref} = state, {:carrier_tls, ref, bytes}) when is_binary(bytes),
    do: {:frame, bytes, state}

  def handle_info(
        %{monitor: monitor, owner: owner} = state,
        {:DOWN, monitor, :process, owner, _}
      ),
      do: {:lost, state}

  def handle_info(_, _), do: :unmatched
  @impl true
  def close(%{owner: owner, ref: ref}),
    do:
      (
        send(owner, {:close, ref})
        :ok
      )

  @impl true
  def handle(state), do: state.owner

  @impl true
  def retirement(state), do: state.owner

  defp await_transfer(owner, ref, gate, spec, options, end_at) do
    monitor = Process.monitor(owner)

    receive do
      {:reserved, ^ref, listener} ->
        try do
          receive do
            {:bind, ^ref, _peer} ->
              connect(owner, ref, gate, spec, options, listener, monitor, end_at)

            {:close, ^ref} ->
              :ok

            {:DOWN, ^monitor, :process, _, _} ->
              :ok
          after
            left(end_at) -> :ok
          end
        after
          if listener, do: :ssl.close(listener, 0)
        end

      :close ->
        :ok
    after
      left(end_at) -> :ok
    end
  end

  defp connect(owner, ref, gate, %{role: :dial} = spec, options, _, monitor, end_at) do
    {:ok, address, _} = numeric(spec.endpoint_host)
    connect_end = min(end_at, now() + spec.connect_timeout_ms)
    opts = Keyword.put(options, :server_name_indication, String.to_charlist(spec.peer_name))

    case :ssl.connect(address, spec.port, opts, left(connect_end)) do
      {:ok, peer} -> selected(peer, owner, ref, gate, spec, monitor, end_at)
      _ -> :ok
    end
  end

  defp connect(owner, ref, gate, %{role: :accept} = spec, options, listener, monitor, end_at),
    do: accept(listener, owner, ref, gate, spec, options, monitor, end_at, 4)

  defp accept(_, _, _, _, _, _, _, _, 0), do: :ok

  defp accept(listener, owner, ref, gate, spec, options, monitor, end_at, candidates) do
    case :ssl.transport_accept(listener, left(end_at)) do
      {:ok, transport} ->
        handshake_end = min(end_at, now() + spec.handshake_timeout_ms)

        case :ssl.handshake(transport, left(handshake_end)) do
          {:ok, peer} ->
            if authentic?(peer, spec.peer_name) do
              :ssl.close(listener, 0)
              selected(peer, owner, ref, gate, spec, monitor, end_at)
            else
              :ssl.close(peer, 0)
              accept(listener, owner, ref, gate, spec, options, monitor, end_at, candidates - 1)
            end

          _ ->
            :ssl.close(transport, 0)
            accept(listener, owner, ref, gate, spec, options, monitor, end_at, candidates - 1)
        end

      _ ->
        :ok
    end
  end

  defp authentic?(peer, expected) do
    with {:ok, @alpn} <- :ssl.negotiated_protocol(peer),
         {:ok, cert} <- :ssl.peercert(peer) do
      identity =
        case numeric(expected) do
          {:ok, address, _} -> {:ip, address}
          _ -> {:dns_id, String.to_charlist(expected)}
        end

      :public_key.pkix_verify_hostname(cert, [identity],
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      )
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  defp selected(peer, owner, ref, gate, spec, monitor, end_at) do
    try do
      if now() < end_at and authentic?(peer, spec.peer_name) do
        send(owner, {:carrier_tls, ref, "connected"})
        idle(peer, owner, ref, gate, monitor)
      end
    after
      :ssl.close(peer, 0)
    end
  end

  defp idle(peer, owner, ref, gate, monitor) do
    :ok = :ssl.setopts(peer, active: :once)

    receive do
      {:send, ^ref, <<_::32, payload::binary>>, end_at, limit} ->
        # The caller supplies its already admitted numeric phase bound. The
        # opaque TLS carrier checks the outer length before reading its body.
        :ok =
          :ssl.setopts(peer,
            active: false,
            packet_size: limit,
            send_timeout: left(end_at),
            send_timeout_close: true
          )

        with true <- left(end_at) > 0,
             :ok <- :ssl.send(peer, payload),
             true <- left(end_at) > 0,
             {:ok, reply} <- :ssl.recv(peer, 0, left(end_at)),
             true <- byte_size(reply) in 5..limit do
          :atomics.put(gate, 1, 0)
          send(owner, {:carrier_tls, ref, <<byte_size(reply)::32, reply::binary>>})
          idle(peer, owner, ref, gate, monitor)
        else
          _ -> :ok
        end

      {:ssl, ^peer, _} ->
        :ok

      {:ssl_closed, ^peer} ->
        :ok

      {:ssl_error, ^peer, _} ->
        :ok

      {:close, ^ref} ->
        :ok

      {:DOWN, ^monitor, :process, _, _} ->
        :ok
    end
  end
end
