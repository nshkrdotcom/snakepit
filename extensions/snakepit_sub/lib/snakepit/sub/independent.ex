if Code.ensure_loaded?(SubInd) do
  defmodule Snakepit.Sub.Independent do
    @moduledoc """
    Asynchronous Independent custody. Persist exact intent before prepare.
    Reconciliation grants cleanup authority only, never a new execution context.
    """
    alias SubInd.Contract.{Handle, RecoveryAnchor}
    alias Snakepit.Sub.Binding

    defp id, do: :crypto.strong_rand_bytes(16)
    defp hex(b), do: Base.encode16(b, case: :lower)
    defp raw(s), do: Base.decode16!(s, case: :lower)

    def valid?(
          %{
            client: %SubInd.Client{route: route},
            namespace: <<_::128>>,
            record: path,
            containment: scope
          } = c
        ) do
      is_binary(path) and Path.type(path) == :absolute and
        Map.keys(c) -- [:client, :namespace, :record, :containment, :profile, :lease_ms] == [] and
        Map.get(c, :lease_ms, 30_000) in 3000..300_000 and
        if route == :local do
          scope == Binding.containment() and not Map.has_key?(c, :profile)
        else
          scope in [:strong, :group] and Map.has_key?(route.profiles, c[:profile])
        end
    end

    def valid?(_), do: false

    def start(%{custody: c, session: sid, exe: exe, argv: args, ttl: ttl} = p, at) do
      opts = [
        session_id: sid,
        operation_id: id(),
        deadline: at,
        deadline_ms: 86_400_000,
        drain_timeout_ms: 2000,
        containment: c.containment,
        detach_policy: :terminate_on_lease_expiry,
        lease_ms: ttl,
        stdout: :capture,
        stderr: :capture,
        output: %{bytes: 524_288, overflow: :block, retention_ms: 30000}
      ]

      {program, opts} =
        if c.client.route == :local do
          {exe, [stdin: :pipe, env_mode: :replace, env: Binding.environment(p)] ++ opts}
        else
          {{:profile, c.profile}, opts}
        end

      with {:ok, t} <- SubInd.submit(c.client, {:plan, c.namespace, program, args}, opts),
           do: {:pending, t, {:plan, p}}
    end

    def advance(
          {:plan, %{custody: c, session: sid} = p},
          {:ok, %{handle: %{id: sid}} = a, bytes},
          at
        ) do
      claim = id()

      record = %{
        "anchor" => RecoveryAnchor.portable(a),
        "raw" => Base.encode64(bytes),
        "claim" => hex(claim),
        "ttl" => a.lease_ms,
        "containment" => Atom.to_string(c.containment),
        "deployment" => p.digest,
        "release" => p.release
      }

      with true <- RecoveryAnchor.matches?(a, bytes),
           :ok <- p.store.reserve(c.record, record),
           {:ok, t} <- SubInd.submit(c.client, {:prepare, a, bytes}, deadline: at),
           do: {:pending, t, {:prepare, c, a, bytes, claim}}
    end

    def advance({:prepare, c, a, bytes, claim}, {:ok, a}, at) do
      with {:ok, t} <- SubInd.submit(c.client, {:connect, a}, attach_id: claim, deadline: at),
           do: {:pending, t, {:connect, a.handle, bytes}}
    end

    def advance({:connect, h, bytes}, {:ok, h}, at) do
      with {:ok, b} <- Binding.bind(h, SubInd),
           {:ok, b} <- Binding.submit(b, {:start, bytes}, at),
           do: {:starting, b}
    end

    def advance(_, _, _), do: :lost

    def retire(%{store: store, custody: c}, sid), do: store.retire(c.record, hex(sid))

    def reclaim(c, store) do
      with true <- valid?(c),
           {:ok, r} <- store.load(c.record),
           a <- restore(r["anchor"], r["ttl"]),
           true <- a.handle.namespace == c.namespace and a.handle.host == c.client.host,
           true <- Atom.to_string(c.containment) == r["containment"],
           true <- RecoveryAnchor.matches?(a, Base.decode64!(r["raw"])),
           true <- a.profile_id == Map.get(c, :profile, "local-explicit"),
           anchor = r["anchor"],
           {:ok, %{"attachment_epoch" => epoch, "anchor" => ^anchor}} when is_binary(epoch) <-
             SubInd.inspect(c.client, c.namespace, a.handle.id),
           {:ok, h} <-
             SubInd.reconnect(c.client, a,
               attach_id: id(),
               expected_epoch: String.to_integer(epoch)
             ) do
        try do
          with {:ok, ref} <- SubInd.bind(h),
               {:ok, %{containment_actual: scope, freshness: :authoritative} = status}
               when scope == c.containment <- command(ref, :reconcile_start),
               :ok <- stop_original(ref, status),
               {:ok, %{cleanup: {:confirmed, ^scope}, containment_actual: ^scope} = proof} <-
                 command(ref, {:wait, :final}),
               :ok <- command(ref, :forget),
               :ok <- store.retire(c.record, hex(h.id)) do
            {:ok, proof}
          else
            {:error, _} = e -> e
            _ -> {:error, :cleanup_unconfirmed}
          end
        after
          SubInd.disconnect(h)
        end
      else
        {:error, _} = e -> e
        _ -> {:error, :unverified_intent}
      end
    rescue
      _ -> {:error, :unverified_intent}
    end

    defp command(ref, op) do
      with {:ok, ticket} <- SubInd.submit(ref, op, timeout: 10_000),
           do: SubInd.await(ticket, 10_000)
    end

    defp stop_original(_, %{final: final}) when not is_nil(final), do: :ok

    defp stop_original(ref, _) do
      # Only the authoritative final can discharge the slot, even if a kill
      # raced exit or its receipt was lost.
      command(ref, :kill)
      :ok
    end

    defp restore(m, ttl) do
      h = %Handle{
        namespace: raw(m["namespace_id"]),
        id: raw(m["session_id"]),
        incarnation: raw(m["generation"]),
        host: m["host_id"]
      }

      a = %RecoveryAnchor{
        handle: h,
        operation_id: raw(m["operation_id"]),
        digest: m["intent_sha256"],
        artifact: m["artifact_sha256"],
        profile_id: m["profile_id"],
        profile_sha256: m["profile_sha256"],
        bytes: m["retained_bytes"],
        claim_ms: m["claim_ms"],
        lease_ms: ttl
      }

      ^m = RecoveryAnchor.portable(a)
      a
    end
  end
end
