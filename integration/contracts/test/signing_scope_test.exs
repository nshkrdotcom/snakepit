defmodule Snakepit.Qualification.SigningScopeTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.Signing
  alias Snakepit.Qualification.Packages.Files

  test "both profiles use the exact fourteen-field shared signing policy" do
    document = policy_fixture()
    assert Signing.policy!(document) == document
    for language <- ~w(python rust) do
      profile = document["profiles"][language]
      assert map_size(profile) == 14
      for field <- ~w(native_scope_sha256 native_scope_shell_sha256 native_scope_powershell_sha256) do
        missing = put_in(document, ["profiles", language], Map.delete(profile, field))
        assert_raise ArgumentError, fn -> Signing.policy!(missing) end
        malformed = put_in(document, ["profiles", language, field], "not-a-sha256")
        assert_raise MatchError, fn -> Signing.policy!(malformed) end
      end
      old = Map.drop(profile, ~w(native_scope_sha256 native_scope_shell_sha256 native_scope_powershell_sha256))
      assert_raise ArgumentError, fn ->
        Signing.policy!(put_in(document, ["profiles", language], old))
      end
      extra = put_in(document, ["profiles", language], Map.put(profile, "unapproved", true))
      assert_raise ArgumentError, fn -> Signing.policy!(extra) end
    end
  end

  test "source inventory and approved policy must agree on every native owner pin" do
    profile = policy_fixture()["profiles"]["rust"]
    {native, source} = native_fixture(profile)
    assert :ok = Signing.validate_native_owner!(native, profile, source)
    for field <- ~w(release_script_sha256 native_scope_sha256 native_scope_shell_sha256 native_scope_powershell_sha256) do
      changed = Map.put(profile, field, Files.sha("different approved validator input " <> field))
      assert_raise MatchError, fn ->
        Signing.validate_native_owner!(native, changed, source)
      end
    end
    changed = update_in(source, ["files", Access.at(0), "bytes"], &(&1 + 1))
    assert_raise MatchError, fn ->
      Signing.validate_native_owner!(native, profile, changed)
    end
  end

  test "the canonical signer receives all six native owner arguments in both actions" do
    # Argument-construction inputs only. These strings are not executables,
    # credentials, signatures, native observations or positive signing evidence.
    profile = policy_fixture()["profiles"]["rust"]
    hash = profile["native_scope_sha256"]
    native = %{"python" => %{"path" => "C:/fixture/python.exe", "sha256" => hash},
      "owner" => %{"sha256" => hash}, "shell" => %{"sha256" => hash},
      "powershell_owner" => %{"sha256" => hash}, "evidence" => "C:/fixture/evidence"}
    expected = [{"-NativePython", native["python"]["path"]}, {"-NativePythonSha256", hash},
      {"-NativeScopeSha256", hash}, {"-NativeScopeShellSha256", hash},
      {"-NativeScopePowerShellSha256", hash}, {"-NativeEvidence", native["evidence"]}]
    for language <- ~w(python rust) do
      arguments = Signing.arguments(profile, "C:/fixture/final.exe", "x86_64-pc-windows-msvc",
        language, "C:/fixture/receipt.json", native)
      pairs = Enum.chunk_every(arguments, 2, 1, :discard)
      for {key, value} <- expected, do: assert(Enum.count(pairs, &(&1 == [key, value])) == 1)
      assert ("-VerifyOnly" in arguments) == (language == "python")
      assert ("-TimestampUrl" in arguments) == (language == "rust")
      assert ["-Receipt", "C:/fixture/receipt.json"] in pairs
    end
  end

  defp policy_fixture do
    # Pure parser/commitment inputs only. They are never exported as signatures,
    # native observations, publisher credentials or qualification evidence.
    hash = Files.sha("synthetic signing policy validator input")
    profile = %{"native_scope_sha256" => hash, "native_scope_shell_sha256" => hash,
      "native_scope_powershell_sha256" => hash,
      "release_script" => "C:/fixture/sub/scripts/release-sign.ps1", "release_script_sha256" => hash,
      "powershell" => "C:/fixture/powershell.exe", "powershell_sha256" => hash,
      "signtool" => "C:/fixture/signtool.exe", "signtool_sha256" => hash,
      "publisher_thumbprint" => String.duplicate("B", 40), "policy_id" => "fixture-policy",
      "store_location" => "CurrentUser", "store_name" => "My",
      "timestamp_url" => "https://fixture.invalid/timestamp"}
    %{"schema" => "snakebridge.windows-signing/1",
      "profiles" => %{"python" => profile, "rust" => profile}}
  end

  defp native_fixture(profile) do
    routes = %{"release_script" => {"scripts/release-sign.ps1", "release_script_sha256"},
      "owner" => {"build_support/native_scope.py", "native_scope_sha256"},
      "shell" => {"build_support/native_scope_shell.py", "native_scope_shell_sha256"},
      "powershell_owner" => {"scripts/native-scope.ps1", "native_scope_powershell_sha256"}}
    files = routes |> Enum.map(fn {_, {path, field}} ->
      %{"path" => path, "mode" => "0o644", "bytes" => 1, "sha256" => profile[field]}
    end) |> Enum.sort_by(& &1["path"])
    source = %{"source_sha256" => Files.tree_hash(files), "files" => files}
    python = %{"path" => "C:/fixture/python.exe", "bytes" => 1,
      "sha256" => Files.sha("synthetic Python validator input")}
    native = Map.new(routes, fn {key, {path, field}} ->
      {key, %{"path" => "C:/fixture/sub/" <> path, "bytes" => 1, "sha256" => profile[field]}}
    end) |> Map.merge(%{"schema" => "snakepit.signing.native-owner/1",
      "sub_source_sha256" => source["source_sha256"], "selected_python" => python,
      "python" => python, "python_image" => python |> Map.delete("bytes") |> Map.put("pyvenv_cfg", nil),
      "evidence" => "C:/fixture/evidence"})
    {native, source}
  end
end
