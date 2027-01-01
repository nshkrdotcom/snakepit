defmodule Snakepit.Core.GuestSession do
  @moduledoc "Pure protocol 4 session selection, authenticated transcript and conservative local horizons."
  alias Snakepit.Core.{Contract, Error, Frame, GuestMessage}
  @profiles ~w(contract_bound constrained_service trusted_dynamic)
  @handler ~w(allowed_access_profiles capabilities supported_limits configured_hard_ms session_principal_policy_ref)
  @caps ~w(copied scoped_buffer serial)
  @grant ~w(mode grant_ms ttl_ms hard_ms cleanup_reserve_ms)
  @maximum 86_400_000

  def principal?(
        %{"kind" => kind, "subject" => subject, "tenant" => tenant, "delegation_id" => delegation} =
          value
      ),
      do:
        map_size(value) == 4 and kind in ~w(local_host authenticated) and
          Contract.id?(subject) and
          Enum.all?([tenant, delegation], &(is_nil(&1) or Contract.id?(&1)))

  def principal?(_), do: false

  def handler?(value) when is_map(value) do
    capabilities = value["capabilities"]
    profiles = value["allowed_access_profiles"]

    Enum.sort(Map.keys(value)) == Enum.sort(@handler) and is_list(profiles) and
      profiles != [] and profiles == Enum.sort(Enum.uniq(profiles)) and
      Enum.all?(profiles, &(&1 in @profiles)) and
      is_map(capabilities) and Enum.sort(Map.keys(capabilities)) == @caps and
      capabilities["copied"] == true and capabilities["serial"] == true and
      is_boolean(capabilities["scoped_buffer"]) and
      limits?(value["supported_limits"], capabilities) and
      is_integer(value["configured_hard_ms"]) and value["configured_hard_ms"] in 1..@maximum and
      Contract.id?(value["session_principal_policy_ref"])
  end

  def handler?(_), do: false

  def limits?(limits, capabilities) when is_map(limits) and is_map(capabilities) do
    ceilings = GuestMessage.limits() |> Map.merge(%{"live_handles" => 1024, "scopes" => 4096})
    resources = ~w(payload_handles live_handles scopes)

    Enum.sort(Map.keys(limits)) == Enum.sort(Map.keys(ceilings)) and
      Enum.all?(limits, fn {key, value} ->
        is_integer(value) and
          value >= if(key in resources and not capabilities["scoped_buffer"], do: 0, else: 1) and
          value <= ceilings[key]
      end) and
      (capabilities["scoped_buffer"] or Enum.all?(resources, &(limits[&1] == 0)))
  end

  def limits?(_, _), do: false

  def profile?(profile) when is_map(profile) do
    handler = profile[:handler]
    access = Map.get(profile, :access_profile, "contract_bound")

    handler?(handler) and principal?(profile[:principal]) and
      access in handler["allowed_access_profiles"] and
      access in @profiles and
      limits?(Map.get(profile, :limits, handler["supported_limits"]), handler["capabilities"]) and
      (access != "constrained_service" or handler["capabilities"]["scoped_buffer"] == false) and
      (Map.get(profile, :interaction, :managed) in [:managed, :custody_only, :hybrid] and
         (Map.get(profile, :interaction, :managed) == :managed or
            Map.get(profile, :channel, :stdio) != :stdio))
  end

  def profile?(_), do: false

  def hello(profile, authority_id, client_id, epoch) do
    handler = profile.handler
    ttl = Map.get(profile, :guest_ttl, Map.get(profile, :ttl))

    mode =
      cond do
        Map.get(profile, :channel, :stdio) == :stdio and ttl != nil -> "managed_lease"
        Map.get(profile, :channel, :stdio) == :stdio -> "linked"
        true -> "fixed"
      end

    hard = min(Map.get(profile, :hard_ms, @maximum), handler["configured_hard_ms"])

    grant =
      if mode == "managed_lease",
        do: ttl,
        else: Map.get(profile, :grant_ms, if(mode == "linked", do: hard, else: 30_000))

    reserve = Map.get(profile, :reserve_ms, 500)
    limits = Map.get(profile, :limits, handler["supported_limits"])
    caps = if handler["capabilities"]["scoped_buffer"], do: @caps, else: ~w(copied serial)

    %{
      "client_id" => client_id,
      "worker_id" => profile.id,
      "authority_id" => authority_id,
      "authority_epoch" => epoch,
      "access_profile" => Map.get(profile, :access_profile, "contract_bound"),
      "session_principal" => profile.principal,
      "release_id" => profile.release,
      "deployment_sha256" => profile.digest,
      "codec_version" => 3,
      "required_capabilities" => caps,
      "limits" => limits,
      "custody_ref" => nil,
      "session_grant" => %{
        "mode" => mode,
        "grant_ms" => grant,
        "ttl_ms" => if(mode == "managed_lease", do: ttl),
        "hard_ms" => hard,
        "cleanup_reserve_ms" => reserve
      },
      "launch_proof" => nil
    }
  end

  def grant?(grant) when is_map(grant) do
    Enum.sort(Map.keys(grant)) == Enum.sort(@grant) and
      grant["mode"] in ~w(linked managed_lease fixed) and
      Enum.all?(
        ~w(grant_ms hard_ms cleanup_reserve_ms),
        &(is_integer(grant[&1]) and grant[&1] in 1..@maximum)
      ) and
      grant["cleanup_reserve_ms"] < grant["grant_ms"] and
      if(grant["mode"] == "managed_lease",
        do:
          is_integer(grant["ttl_ms"]) and grant["ttl_ms"] in 3000..300_000 and
            grant["grant_ms"] == grant["ttl_ms"],
        else: is_nil(grant["ttl_ms"])
      )
  end

  def grant?(_), do: false

  def prove_request(packet, nil), do: packet

  def prove_request(packet, <<_::256>> = secret) do
    payload = payload(packet)

    mac =
      :crypto.mac(:hmac, :sha256, secret, [
        "snakepit-guest/4 hello",
        <<0, byte_size(payload)::32>>,
        payload
      ])

    put_in(packet, ["body", "launch_proof"], Base.encode16(mac, case: :lower))
  end

  def admit(reply, request, hello_origin, now, secret) do
    body = reply["body"]
    sent = request["body"]

    with true <- GuestMessage.hello_reply?(body, sent),
         true <- grant?(body["session_grant"]),
         true <- verify_proof(reply, request, secret),
         until = hello_origin + body["grant_remaining_ms"],
         hard = hello_origin + body["hard_remaining_ms"],
         reserve = body["session_grant"]["cleanup_reserve_ms"],
         true <- now + reserve < min(until, hard) do
      {:ok,
       %{
         mode: body["session_grant"]["mode"],
         until: until,
         hard: hard,
         reserve: reserve,
         ttl: body["session_grant"]["ttl_ms"],
         sequence: 0,
         renewal_origin: nil,
         timer: nil,
         renew_timer: nil,
         pending: false,
         due: false
       }}
    else
      _ -> {:error, Error.new(:invalid_hello)}
    end
  rescue
    _ -> {:error, Error.new(:invalid_hello)}
  end

  def usable?(grant, now, deadline) when is_map(grant),
    do: now < deadline and deadline + grant.reserve < min(grant.until, grant.hard)

  def usable?(_, _, _), do: false

  def renew(grant, body, request, now) do
    renewal = request["renewal_seq"]

    with true <- grant.mode == "managed_lease" and is_integer(grant.renewal_origin),
         true <-
           Enum.sort(Map.keys(body)) ==
             ~w(fence grant_remaining_ms hard_remaining_ms lease_ms renewal_seq),
         true <-
           body["fence"] == request["fence"] and body["renewal_seq"] == renewal and
             body["lease_ms"] == grant.ttl,
         true <- renewal == Integer.to_string(grant.sequence),
         true <-
           Enum.all?(
             ~w(grant_remaining_ms hard_remaining_ms),
             &(is_integer(body[&1]) and body[&1] in 1..@maximum)
           ),
         until = min(grant.hard, grant.renewal_origin + body["grant_remaining_ms"]),
         hard = min(grant.hard, grant.renewal_origin + body["hard_remaining_ms"]),
         true <- now + grant.reserve < min(until, hard) do
      {:ok, %{grant | until: until, hard: hard, renewal_origin: nil}}
    else
      _ -> {:error, Error.new(:invalid_renewal)}
    end
  end

  def cleanup?(%{"state" => "complete"} = result), do: map_size(result) == 1

  def cleanup?(%{"state" => "unresolved", "reason_code" => reason} = result),
    do:
      map_size(result) == 2 and
        reason in ~w(finalizer_failed abort_failed handler_invalid handler_panic cleanup_unknown)

  def cleanup?(_), do: false

  defp verify_proof(reply, _request, nil), do: reply["body"]["launch_proof"] == nil

  defp verify_proof(reply, request, <<_::256>> = secret) do
    with proof when is_binary(proof) <- reply["body"]["launch_proof"],
         {:ok, actual} <- Base.decode16(proof, case: :lower),
         true <- byte_size(actual) == 32 do
      h = payload(put_in(request, ["body", "launch_proof"], nil))
      r = payload(put_in(reply, ["body", "launch_proof"], nil))

      expected =
        :crypto.mac(:hmac, :sha256, secret, [
          "snakepit-guest/4 ready",
          <<0, byte_size(h)::32>>,
          h,
          <<byte_size(r)::32>>,
          r
        ])

      :crypto.hash_equals(actual, expected)
    else
      _ -> false
    end
  end

  defp payload(packet) do
    <<_::32, bytes::binary>> = Frame.encode(packet)
    bytes
  end
end
