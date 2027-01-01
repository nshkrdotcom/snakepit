defmodule Snakepit.Managed.IntentTest do
  use ExUnit.Case, async: true
  alias Snakepit.Managed.Intent
  alias Snakepit.Sub.Independent
  alias SubCore.Contract.Error
  alias SubInd.Contract.{Handle, RecoveryAnchor}

  setup context do
    if dir = context[:tmp_dir], do: on_exit(fn -> File.rm_rf!(dir) end)
    :ok
  end

  defp record do
    bytes = "exact original START bytes"
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

    anchor = %RecoveryAnchor{
      handle: %Handle{
        namespace: <<1::128>>,
        id: <<2::128>>,
        incarnation: <<3::128>>,
        host: "host"
      },
      operation_id: <<4::128>>,
      digest: digest,
      artifact: String.duplicate("a", 64),
      bytes: 4096,
      claim_ms: 500,
      profile_sha256: digest,
      lease_ms: 3000
    }

    %{
      "anchor" => RecoveryAnchor.portable(anchor),
      "raw" => Base.encode64(bytes),
      "claim" => Base.encode16(<<5::128>>, case: :lower),
      "ttl" => 3000,
      "containment" => "group",
      "deployment" => String.duplicate("b", 64),
      "release" => String.duplicate("c", 64)
    }
  end

  test "recovery requires the original binding and distinguishes no start from cleanup" do
    saved = record()

    terminal = %{
      "anchor" => saved["anchor"],
      "lease_ms" => saved["ttl"],
      "attachment_epoch" => nil,
      "attach_id" => nil,
      "record" => %{"locked" => false, "phase" => "settled", "scope" => "group"}
    }

    live = %{
      terminal
      | "attachment_epoch" => "2",
        "attach_id" => saved["claim"],
        "record" => %{"locked" => true, "phase" => "sealed"}
    }

    wrong_scope = put_in(terminal, ["record", "scope"], "root")
    negative = put_in(wrong_scope, ["record", "phase"], "never_started")
    assert :settled = Intent.recovery(saved, terminal)
    assert {:reconnect, 2} = Intent.recovery(saved, live)
    assert :never_started = Intent.recovery(saved, negative)

    assert {:error, :unverified_intent} =
             Intent.recovery(Map.put(saved, "confirmed", "group"), negative)

    assert {:error, :unverified_intent} = Intent.recovery(saved, wrong_scope)

    for row <- [live, terminal, negative] do
      for other <- [
            Map.delete(row, "lease_ms"),
            %{row | "lease_ms" => 3001},
            %{row | "anchor" => nil},
            put_in(row, ["anchor", "claim_ms"], 600),
            put_in(row, ["record", "locked"], !row["record"]["locked"])
          ] do
        assert {:error, :unverified_intent} = Intent.recovery(saved, other)
      end
    end
  end

  test "recovery restores the transport from the pinned profile, independent of host name" do
    saved = record()
    assert {:ok, %{handle: %{mode: :local_independent}}} = Intent.anchor(saved)
    remote = put_in(saved, ["anchor", "profile_id"], "worker")
    assert {:ok, %{handle: %{mode: :remote_independent}}} = Intent.anchor(remote)
  end

  @tag :tmp_dir
  test "exclusive record survives until matching synced proof and retirement", %{tmp_dir: dir} do
    path = Path.join(dir, "slot")
    intent = record()
    sid = intent["anchor"]["session_id"]
    assert :ok = Intent.reserve(path, intent)
    assert {:error, :eexist} = Intent.reserve(path, intent)
    assert {:error, _} = Intent.retire(path, sid)
    assert {:error, _} = Intent.confirm(path, "other", :group)
    assert :ok = Intent.confirm(path, sid, :group)
    assert :ok = Intent.confirm(path, sid, :group)
    assert {:ok, %{"confirmed" => "group"}} = Intent.load(path)
    assert :ok = Intent.retire(path, sid)
    refute File.exists?(path)
  end

  @tag :tmp_dir
  test "only a definitive first prepare refusal discards the persisted intent", %{tmp_dir: dir} do
    intent = record()
    assert {:ok, anchor} = Intent.anchor(intent)
    identity = Snakepit.Sub.Independent.Protocol.identity(anchor.handle)
    acquire = make_ref()
    ticket = make_ref()

    refusal = %Error{
      code: :invalid_spec,
      stage: :bootstrap,
      retry: :never,
      session_id: anchor.handle.id,
      operation_id: anchor.operation_id,
      detail: %{
        effect: :not_reserved_by_attempt,
        reason: "invalid_endpoint",
        namespace: anchor.handle.namespace,
        incarnation: anchor.handle.incarnation
      }
    }

    for {error, phase, prepared?, effect} <- [
          {refusal, :prepare, false, :not_applied},
          {%{refusal | stage: :agent}, :prepare, false, :not_applied},
          {Error.new(:busy, :spawn, :safe), :prepare, false, :not_applied},
          {%{refusal | operation_id: <<9::128>>}, :prepare, false, :possible},
          {%{refusal | detail: %{}}, :prepare, false, :possible},
          {Error.new(:outcome_unknown, :agent, :reconcile), :prepare, false, :possible},
          {Error.new(:busy, :spawn, :safe), :connect, true, :possible}
        ] do
      path = Path.join(dir, Base.encode16(:crypto.strong_rand_bytes(16), case: :lower))
      assert :ok = Intent.reserve(path, intent)

      state = %{
        ticket: ticket,
        phase: phase,
        prepared?: prepared?,
        acquire: acquire,
        identity: identity,
        anchor: anchor,
        record: intent,
        profile: %{store: Intent, custody: %{record: path}}
      }

      assert {_, [{:failed, ^acquire, failure}]} =
               Independent.message(state, {:sub_reply, ticket, {:error, error}})

      assert failure.effect == effect
      assert failure.identity == identity

      if effect == :not_applied do
        refute File.exists?(path)
      else
        assert {:ok, ^intent} = Intent.load(path)
      end
    end
  end

  @tag :tmp_dir
  test "partial extra injected and nonmap records remain fenced", %{tmp_dir: dir} do
    path = Path.join(dir, "slot")
    valid = JSON.encode!(record())

    for bytes <- [
          "",
          "null",
          "[]",
          "{}",
          "1",
          "\"group\"\n\"group\"",
          "null\n\"group\"",
          valid <> "\n",
          valid <> "\n\"group\"\n\"group\"",
          valid <> "\n\"strong\"",
          JSON.encode!(Map.put(record(), "confirmed", "group")),
          String.duplicate("x", 524_289),
          binary_part(valid, 0, byte_size(valid) - 1)
        ] do
      File.write!(path, bytes)
      assert {:error, :unverified_intent} = Intent.load(path)
      assert {:error, _} = Intent.retire(path, record()["anchor"]["session_id"])
      assert File.read!(path) == bytes
    end
  end

  @tag :tmp_dir
  test "bytes claim digests and exact keys are validated before persistence", %{tmp_dir: dir} do
    path = Path.join(dir, "slot")
    intent = record()

    invalid = [
      Map.put(intent, "extra", true),
      Map.put(intent, "raw", "not-base64"),
      Map.put(intent, "claim", String.duplicate("0", 32)),
      Map.put(intent, "ttl", 0),
      put_in(intent, ["anchor", "operation_id"], "other"),
      put_in(intent, ["anchor", "intent_sha256"], String.duplicate("d", 64))
    ]

    for record <- invalid do
      assert {:error, _} = Intent.reserve(path, record)
      refute File.exists?(path)
    end

    assert :ok = Intent.reserve(path, intent)
    assert :ok = Intent.discard_unstarted(path, intent)
  end
end
