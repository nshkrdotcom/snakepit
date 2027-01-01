defmodule Snakepit.Qualification.Signing do
  @moduledoc "Pinned author-time production signature verification before native fixture hashes."
  alias Snakepit.Qualification.Packages.{Command, Files}

  @profile_keys ~w(policy_id powershell powershell_sha256 publisher_thumbprint release_script release_script_sha256 signtool signtool_sha256 store_location store_name timestamp_url)
  @names ~w(python rust_default rust_observed rust_renewal rust_renewal_observed)

  def finalize!(ctx, binaries), do: finalize_set!(ctx, binaries, @names)

  def native_tls!(ctx, executable),
    do: finalize_set!(ctx, [{"rust_tls_histories", executable, "rust"}], ["rust_tls_histories"])

  def native_local!(ctx, helper, executable),
    do:
      finalize_set!(
        ctx,
        [{"rust_local_helper", helper, "rust"}, {"rust_local_histories", executable, "rust"}],
        ["rust_local_helper", "rust_local_histories"]
      )

  defp finalize_set!(ctx, binaries, names) do
    true = Enum.map(binaries, &elem(&1, 0)) == names

    case :os.type() do
      {:unix, :linux} ->
        true =
          String.ends_with?(ctx.target, "-unknown-linux-gnu") and
            is_nil(ctx.inputs["windows_signing"])

        %{
          "state" => "not_applicable",
          "target" => ctx.target,
          "policy_sha256" => nil,
          "artifacts" => []
        }

      {:win32, _} ->
        true = ctx.target in ~w(x86_64-pc-windows-msvc aarch64-pc-windows-msvc)
        pin = ctx.inputs["windows_signing"]
        Files.verify_artifact!(pin)
        raw = Files.read(pin["path"], 65_536)
        policy = Files.json(raw) |> policy!()
        File.write!(Path.join(ctx.logs, "signature-policy.json"), raw, [:exclusive, :sync])

        records =
          Enum.map(binaries, fn {name, executable, language} ->
            profile = policy["profiles"][language]
            verify_tools!(profile)
            receipt_name = "signature-" <> name <> ".json"
            receipt_path = Path.join(ctx.logs, receipt_name)
            args = arguments(profile, executable, ctx.target, language, receipt_path)

            {_, command} =
              Command.run!(profile["powershell"], args, ctx.root, [], ctx.logs, 600_000)

            verify_tools!(profile)
            receipt = Files.read_json(receipt_path)
            artifact = Files.artifact(executable)
            validate_receipt!(receipt, artifact, profile, ctx.target)

            %{
              "name" => name,
              "language" => language,
              "receipt" => receipt_name,
              "receipt_sha256" => Files.sha(Files.read(receipt_path)),
              "artifact" => artifact,
              "command" => command
            }
          end)

        true = Files.sha(Files.read(pin["path"], 65_536)) == Files.sha(raw)

        result = %{
          "state" => "verified_final_bytes",
          "target" => ctx.target,
          "policy_sha256" => Files.sha(raw),
          "artifacts" => records
        }

        verify_set!(result, ctx.target, ctx.logs, names)
        result

      _ ->
        Files.fail("unsupported native fixture signing host")
    end
  end

  @doc "Validate retained copied signing evidence without inventing or rerunning a remote signing action."
  def verify_build!(record, target, commands), do: verify_set!(record, target, commands, @names)

  defp verify_set!(record, target, commands, names) do
    Files.keys!(record, ~w(state target policy_sha256 artifacts))
    true = record["target"] == target

    if String.ends_with?(target, "-unknown-linux-gnu") do
      true =
        record["state"] == "not_applicable" and record["policy_sha256"] == nil and
          record["artifacts"] == []
    else
      true =
        target in ~w(x86_64-pc-windows-msvc aarch64-pc-windows-msvc) and
          record["state"] == "verified_final_bytes"

      raw = Files.read(Path.join(commands, "signature-policy.json"), 65_536)
      true = Files.sha(raw) == record["policy_sha256"]
      policy = Files.json(raw) |> policy!()
      true = Enum.map(record["artifacts"], & &1["name"]) == names

      for entry <- record["artifacts"] do
        Files.keys!(entry, ~w(name language receipt receipt_sha256 artifact command))
        true = entry["language"] == if(entry["name"] == "python", do: "python", else: "rust")
        true = entry["receipt"] == "signature-" <> entry["name"] <> ".json"
        path = Path.join(commands, entry["receipt"])
        true = Files.sha(Files.read(path)) == entry["receipt_sha256"]
        profile = policy["profiles"][entry["language"]]
        validate_receipt!(Files.read_json(path), entry["artifact"], profile, target)
        command = entry["command"]
        :ok = Snakepit.Qualification.Packages.validate_command!(command)

        true =
          command["program"] == profile["powershell"] and
            command["executable_sha256"] == profile["powershell_sha256"]

        [original_receipt] =
          command["args"]
          |> Enum.chunk_every(2, 1, :discard)
          |> Enum.flat_map(fn [key, value] -> if(key == "-Receipt", do: [value], else: []) end)

        true = Path.basename(Path.expand(original_receipt)) == entry["receipt"]

        expected =
          arguments(
            profile,
            entry["artifact"]["path"],
            target,
            entry["language"],
            original_receipt
          )

        true = command["args"] == expected
      end
    end

    :ok
  end

  @doc false
  def arguments(profile, executable, target, language, receipt) do
    base = [
      "-NoProfile",
      "-NonInteractive",
      "-File",
      profile["release_script"],
      "-Path",
      executable,
      "-Target",
      target,
      "-SignTool",
      profile["signtool"],
      "-Thumbprint",
      profile["publisher_thumbprint"],
      "-PolicyId",
      profile["policy_id"]
    ]

    action =
      if language == "python",
        do: ["-VerifyOnly"],
        else: [
          "-StoreLocation",
          profile["store_location"],
          "-StoreName",
          profile["store_name"],
          "-TimestampUrl",
          profile["timestamp_url"]
        ]

    base ++ action ++ ["-Receipt", receipt]
  end

  def policy!(document) do
    Files.keys!(document, ~w(schema profiles))
    true = document["schema"] == "snakebridge.windows-signing/1"
    Files.keys!(document["profiles"], ~w(python rust))

    for {_, profile} <- document["profiles"] do
      Files.keys!(profile, @profile_keys)
      true = Enum.all?(~w(powershell signtool release_script), &absolute?(profile[&1]))

      true =
        Enum.all?(
          ~w(powershell_sha256 signtool_sha256 release_script_sha256),
          &Files.digest?(profile[&1])
        )

      true =
        is_binary(profile["publisher_thumbprint"]) and
          Regex.match?(~r/\A[0-9A-F]{40}\z/, profile["publisher_thumbprint"])

      true =
        is_binary(profile["policy_id"]) and
          Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.+-]{0,63}\z/, profile["policy_id"])

      true =
        profile["store_location"] in ~w(CurrentUser LocalMachine) and
          is_binary(profile["store_name"]) and
          Regex.match?(~r/\A[A-Za-z0-9_-]{1,64}\z/, profile["store_name"])

      %URI{scheme: "https", host: host, userinfo: nil, fragment: nil} =
        URI.parse(profile["timestamp_url"])

      true = is_binary(host) and host != "" and byte_size(profile["timestamp_url"]) <= 4096
    end

    document
  end

  defp absolute?(path),
    do:
      is_binary(path) and byte_size(path) in 1..4096 and
        (String.starts_with?(path, "/") or Regex.match?(~r/\A[A-Za-z]:[\\\/]/, path)) and
        not String.contains?(path, <<0>>) and
        Enum.all?(String.split(path, ["/", "\\"]), &(&1 not in [".", ".."]))

  defp verify_tools!(profile) do
    for name <- ~w(powershell signtool release_script) do
      true = Files.sha(Files.read(profile[name])) == profile[name <> "_sha256"]
    end
  end

  defp validate_receipt!(receipt, artifact, profile, target) do
    Files.keys!(
      receipt,
      ~w(artifacts policy_id publisher_thumbprint schema target timestamp_required trust)
    )

    true =
      receipt["schema"] == "sub.signature-receipt/1" and receipt["trust"] == "release" and
        receipt["target"] == target and receipt["policy_id"] == profile["policy_id"] and
        receipt["publisher_thumbprint"] == profile["publisher_thumbprint"] and
        receipt["timestamp_required"] == true

    [signed] = receipt["artifacts"]
    Files.keys!(signed, ~w(embedded_signatures path sha256 size))
    Files.keys!(artifact, ~w(path bytes sha256))

    true =
      Path.expand(signed["path"]) == Path.expand(artifact["path"]) and
        signed["sha256"] == artifact["sha256"] and signed["size"] == artifact["bytes"] and
        signed["embedded_signatures"] in 1..128

    :ok
  end
end
