defmodule Snakepit.Test.GuestFixture do
  @moduledoc false
  alias Snakepit.Core.{Admission, Catalog, GuestMessage, Principal}
  def id(char), do: String.duplicate(char, 32)

  def principal,
    do: %{
      "kind" => "local_host",
      "subject" => "application",
      "tenant" => nil,
      "delegation_id" => nil
    }

  def handler,
    do: %{
      "allowed_access_profiles" => ["contract_bound"],
      "capabilities" => %{"copied" => true, "serial" => true, "scoped_buffer" => true},
      "supported_limits" => GuestMessage.limits(),
      "configured_hard_ms" => 20_000,
      "session_principal_policy_ref" => "fixture-policy"
    }

  def profile(profile) do
    policy = fn request, authority, access ->
      if access.principal == Principal.local() and
           access.dispatch.namespace in ["example", "snakepit.resource"] do
        catalog = profile[:catalog]
        deployment = if catalog, do: catalog.deployment_id, else: "fixture-deployment"

        {:ok,
         %Admission.Evidence{
           authority: authority,
           deployment_id: deployment,
           bindings: if(catalog, do: Catalog.bindings(catalog), else: %{}),
           isolation: :external
         },
         %Admission.Grant{
           authority: authority,
           deployment_id: deployment,
           request: request,
           access: access
         }}
      else
        {:error, Snakepit.Core.Error.new(:admission_denied)}
      end
    end

    Map.merge(%{handler: handler(), principal: principal(), admission_policy: policy}, profile)
  end

  def hello(ttl \\ nil) do
    %{
      "client_id" => id("1"),
      "worker_id" => "worker",
      "authority_id" => "authority",
      "authority_epoch" => id("2"),
      "release_id" => String.duplicate("a", 64),
      "deployment_sha256" => String.duplicate("b", 64),
      "codec_version" => 3,
      "access_profile" => "contract_bound",
      "session_principal" => principal(),
      "required_capabilities" => ~w(copied scoped_buffer serial),
      "limits" => GuestMessage.limits(),
      "custody_ref" => nil,
      "launch_proof" => nil,
      "session_grant" => %{
        "mode" => if(ttl, do: "managed_lease", else: "linked"),
        "grant_ms" => ttl || 20_000,
        "ttl_ms" => ttl,
        "hard_ms" => 20_000,
        "cleanup_reserve_ms" => 10
      }
    }
  end

  def fence(hello \\ hello()),
    do: %{
      "worker_id" => hello["worker_id"],
      "authority_id" => hello["authority_id"],
      "authority_epoch" => hello["authority_epoch"],
      "domain_epoch" => id("6"),
      "session_id" => id("5"),
      "incarnation_id" => id("6"),
      "custody_ref" => hello["custody_ref"]
    }

  def ready(body) do
    Map.take(
      body,
      ~w(client_id release_id deployment_sha256 codec_version access_profile session_principal limits session_grant)
    )
    |> Map.merge(%{
      "fence" => fence(body),
      "capabilities" => handler()["capabilities"],
      "grant_remaining_ms" => body["session_grant"]["grant_ms"],
      "hard_remaining_ms" => body["session_grant"]["hard_ms"],
      "launch_proof" => nil
    })
  end

  def grant(ttl \\ nil),
    do: %{
      mode: if(ttl, do: "managed_lease", else: "linked"),
      until: 10_000,
      hard: 20_000,
      reserve: 10,
      ttl: ttl,
      sequence: 0,
      renewal_origin: nil,
      timer: nil,
      renew_timer: nil,
      pending: false,
      due: false
    }

  def facts(sid, overrides \\ %{}) do
    original = %{
      "provider" => "fixture.owner",
      "owner_id" => Base.encode16(sid, case: :lower),
      "generation" => id("2"),
      "obligation_id" => id("3")
    }

    identity =
      Snakepit.Custody.seal_identity(
        %{owner_token: sid, generation: 2},
        "fixture.owner",
        original
      )

    Map.merge(
      %{
        identity: identity,
        custody_ref: identity.custody_ref,
        original_identity: original,
        canonical_identity: identity.canonical_identity,
        freshness: :authoritative,
        containment_actual: :group,
        os_pid: 1,
        stdout: %{next: 0, ack: 0},
        stderr: %{next: 0, ack: 0},
        final: nil,
        lease: nil
      },
      overrides
    )
  end

  def start(state, step) do
    {starting, _} = step.(state, :start, 0)

    {token, _} =
      Enum.find(starting.pending, fn {_, pending} -> pending.command == :prepare_carrier end)

    step.(starting, {:carrier_prepared, token, {:ok, "opaque-fixture-bootstrap"}}, 0)
  end
end
