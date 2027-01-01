defmodule Snakepit.Qualification.Certificates do
  @moduledoc false

  @peers %{
    native: [
      {"service", "foundation.service.invalid"},
      {"controller", "foundation.controller.invalid"},
      {"other", "other.controller.invalid"}
    ],
    python: [{"service", "service.invalid"}, {"controller", "controller.invalid"}]
  }

  # Both checkout tests exercise Python's actual TLS adapter with case-local PEM files.
  def with_python!(fun) do
    openssl = System.find_executable("openssl") || git_openssl!()

    root =
      Path.join(System.tmp_dir!(), "snake-tls-" <> Base.encode16(:crypto.strong_rand_bytes(16)))

    File.mkdir!(root)

    try do
      issue_files!(root, :python, fn args ->
        {_, 0} = System.cmd(openssl, args, cd: root, stderr_to_stdout: true)
      end)

      fun.(root)
    after
      File.rm_rf!(root)
    end
  end

  defp git_openssl! do
    with {:win32, _} <- :os.type(),
         git when is_binary(git) <- System.find_executable("git"),
         path = Path.expand("../usr/bin/openssl.exe", Path.dirname(git)),
         true <- File.regular?(path) do
      path
    else
      _ -> raise "OpenSSL is required for the TLS fixture"
    end
  end

  def issue!(root, profile, run) do
    File.mkdir!(root)
    issue_files!(root, profile, run)
  end

  defp issue_files!(root, profile, run) do
    File.chmod!(root, 0o700)
    peers = Map.fetch!(@peers, profile)

    run.([
      "req",
      "-x509",
      "-newkey",
      "rsa:2048",
      "-nodes",
      "-days",
      "1",
      "-subj",
      "/CN=foundation-private-test-ca",
      "-keyout",
      "ca.key",
      "-out",
      "ca.pem"
    ])

    for {{name, identity}, serial} <- Enum.with_index(peers, 1) do
      File.write!(
        Path.join(root, name <> ".ext"),
        "basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=DNS:" <>
          identity <> "\n"
      )

      run.([
        "req",
        "-new",
        "-newkey",
        "rsa:2048",
        "-nodes",
        "-subj",
        "/CN=" <> identity,
        "-keyout",
        name <> ".key",
        "-out",
        name <> ".csr"
      ])

      run.([
        "x509",
        "-req",
        "-in",
        name <> ".csr",
        "-CA",
        "ca.pem",
        "-CAkey",
        "ca.key",
        "-set_serial",
        Integer.to_string(serial),
        "-days",
        "1",
        "-extfile",
        name <> ".ext",
        "-out",
        name <> ".pem"
      ])
    end

    if profile == :native do
      for {name, _} <- peers do
        run.(["x509", "-in", name <> ".pem", "-outform", "DER", "-out", name <> ".der"])

        run.([
          "pkcs8",
          "-topk8",
          "-nocrypt",
          "-in",
          name <> ".key",
          "-outform",
          "DER",
          "-out",
          name <> ".key.der"
        ])
      end

      run.(["x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der"])
    end

    for p <- Path.wildcard(Path.join(root, "*.key*")), do: File.chmod!(p, 0o600)
    root
  end
end
