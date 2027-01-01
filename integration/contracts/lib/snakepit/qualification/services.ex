defmodule Snakepit.Qualification.Services do
  @moduledoc "Actual fresh external SDK processes, consuming only verified extracted packages."
  alias Snakepit.Qualification.Packages.{Files, Command}
  alias Snakepit.Core.{Admission, Error, GuestMessage, Principal}
  alias Snakepit.Worker.Endpoint
  alias Snakepit.Qualification.ServiceOwner
  @fixtures Path.expand("../../../fixtures/foundation", __DIR__)
  @principal %{
    "kind" => "authenticated",
    "subject" => "foundation-controller",
    "tenant" => nil,
    "delegation_id" => nil
  }
  @limit 65_536
  def now, do: System.monotonic_time(:millisecond)
  def id(bytes \\ 16), do: Base.encode16(:crypto.strong_rand_bytes(bytes), case: :lower)
  def principal, do: %Principal{kind: :authenticated, subject: "foundation-controller"}

  def prepare(host, output) do
    Files.fresh!(output)
    inputs = Files.read_json(host["fixture_inputs"])

    Files.keys!(
      inputs,
      ~w(schema address readiness_ms grant_ms hard_ms cleanup_reserve_ms windows_signing)
    )

    unless inputs["schema"] == "snakepit.foundation.fixtures/1" and
             match?({:ok, _, _}, Snakepit.Carrier.TLS.numeric(inputs["address"])) and
             inputs["readiness_ms"] in 1000..10_000 and inputs["grant_ms"] in 1000..60_000 and
             inputs["hard_ms"] in 1000..120_000 and inputs["cleanup_reserve_ms"] in 1..500 and
             inputs["grant_ms"] > inputs["cleanup_reserve_ms"],
           do: Files.fail("invalid finite service fixture inputs")

    pkg = host["packages"]

    cargo =
      Snakepit.Qualification.Packages.verified_cargo_artifacts!(pkg["artifacts"], pkg["results"])

    original = Files.read_json(pkg["artifacts"])
    capsule = Path.dirname(Path.expand(pkg["artifacts"]))
    artifacts = rebase(original, original["root"], capsule)

    Files.verify_inventory!(
      Path.join(capsule, "cargo-home/registry"),
      artifacts["cargo_registry"]
    )

    Enum.each(artifacts["runtime_wheels"], &Files.verify_artifact!/1)
    Files.verify_artifact!(artifacts["runtime_requirements"])

    ctx = %{
      root: output,
      host: host,
      inputs: inputs,
      logs: Path.join(output, "commands"),
      env: [
        {"PYTHONPATH", nil},
        {"PYTHONHOME", nil},
        {"PYTHONDONTWRITEBYTECODE", "1"},
        {"CARGO_NET_OFFLINE", "true"},
        {"RUSTFLAGS", nil},
        {"CARGO_ENCODED_RUSTFLAGS", nil}
      ],
      target: host["target"],
      artifacts: artifacts,
      cargo: cargo,
      capsule: capsule
    }

    python = build_python(ctx)
    {rust, observed} = build_rust(ctx)

    renewal =
      Path.join(
        Path.dirname(rust),
        "native_renewal" <> if(match?({:win32, _}, :os.type()), do: ".exe", else: "")
      )

    observed_renewal = Path.join(Path.dirname(observed), Path.basename(renewal))

    signatures =
      Snakepit.Qualification.Signing.finalize!(ctx, [
        {"python", python, "python"},
        {"rust_default", rust, "rust"},
        {"rust_observed", observed, "rust"},
        {"rust_renewal", renewal, "rust"},
        {"rust_renewal_observed", observed_renewal, "rust"}
      ])

    for artifact <- cargo, do: Files.verify_inventory!(artifact["root"], artifact["inventory"])

    receipt = %{
      "schema" => "snakepit.foundation.service-build/1",
      "target" => ctx.target,
      "package_artifacts_sha256" => Files.sha(Files.read(pkg["artifacts"])),
      "source" => Files.inventory(@fixtures),
      "python" => %{
        "executable" => python,
        "sha256" => Files.sha(Files.read(python)),
        "source" => "verified installed wheel runtime; actual command receipts"
      },
      "rust_default" => Files.artifact(rust),
      "rust_observed" => Files.artifact(observed),
      "rust_renewal" => Files.artifact(renewal),
      "signatures" => signatures,
      "renewal_sources" =>
        Map.new([{"python", "py"}, {"rust", "rs"}], fn {language, suffix} ->
          {language, Files.sha(Files.read(Path.join(@fixtures, "native_renewal." <> suffix)))}
        end),
      "commands" => Files.inventory(ctx.logs),
      "observation_cfg" => "snakepit_qualification; actual bound-port observation only",
      "default_positive" => "DIST-C05 verified installed Cargo consumer is required independently"
    }

    Files.write_json(Path.join(output, "build.json"), receipt)

    Map.merge(ctx, %{
      python: python,
      rust: rust,
      rust_observed: observed,
      signatures: signatures,
      executables: Map.new([python, rust, observed], &{&1, Files.artifact(&1)})
    })
  end

  defp rebase(value, old, new) when is_binary(value) do
    cond do
      value == old -> new
      String.starts_with?(value, old <> "/") -> new <> String.replace_prefix(value, old, "")
      true -> value
    end
  end

  defp rebase(value, old, new) when is_list(value), do: Enum.map(value, &rebase(&1, old, new))

  defp rebase(value, old, new) when is_map(value),
    do: Map.new(value, fn {k, v} -> {k, rebase(v, old, new)} end)

  defp rebase(value, _, _), do: value

  defp python_path(root),
    do:
      Path.join(
        root,
        if(match?({:win32, _}, :os.type()), do: "Scripts/python.exe", else: "bin/python")
      )

  defp build_python(ctx) do
    wheels = Path.join(ctx.root, "wheels")
    File.mkdir!(wheels)
    packages = ctx.artifacts["artifacts"]["python"]

    unless Enum.sort(Enum.map(packages, & &1["name"])) == ~w(snakebridge-guest snakepit-guest),
      do: Files.fail("exact Python SDK set required")

    for p <- packages do
      Files.verify_artifact!(p["wheel"])
      Files.verify_inventory!(p["root"], p["inventory"])
    end

    for a <- Enum.map(packages, & &1["wheel"]) ++ ctx.artifacts["runtime_wheels"] do
      File.cp!(a["path"], Path.join(wheels, Path.basename(a["path"])))
    end

    requirements = Path.join(ctx.root, "requirements.txt")

    File.write!(requirements, [
      Enum.map(
        packages,
        &(&1["name"] <> "==2.0.0 --hash=sha256:" <> &1["wheel"]["sha256"] <> "\n")
      ),
      Files.read(ctx.artifacts["runtime_requirements"]["path"])
    ])

    runtime = Path.join(ctx.root, "python-runtime")

    native_command!(
      ctx,
      ctx.host["tools"]["python"],
      ["-m", "venv", "--copies", runtime],
      ctx.root,
      ctx.env
    )

    interpreter = python_path(runtime)

    native_command!(
      ctx,
      interpreter,
      [
        "-m",
        "pip",
        "install",
        "--no-index",
        "--find-links",
        wheels,
        "--require-hashes",
        "-r",
        requirements
      ],
      ctx.root,
      ctx.env
    )

    native_command!(
      ctx,
      interpreter,
      [
        "-I",
        "-c",
        "import pathlib,sys,snakepit_guest; assert sys.version_info >= (3,13); assert pathlib.Path(snakepit_guest.__file__).is_relative_to(pathlib.Path(sys.prefix)); print(sys.version)"
      ],
      ctx.root,
      ctx.env
    )

    File.cp!(Path.join(@fixtures, "python_service.py"), Path.join(ctx.root, "python_service.py"))
    File.cp!(Path.join(@fixtures, "native_renewal.py"), Path.join(ctx.root, "native_renewal.py"))
    interpreter
  end

  defp build_rust(ctx) do
    root = Path.join(ctx.root, "rust-consumer")
    File.mkdir!(root)
    File.mkdir!(Path.join(root, "src"))
    File.cp!(Path.join(@fixtures, "rust_service.rs"), Path.join(root, "src/main.rs"))
    File.mkdir!(Path.join(root, "src/bin"))

    File.cp!(
      Path.join(@fixtures, "native_renewal.rs"),
      Path.join(root, "src/bin/native_renewal.rs")
    )

    patch =
      Enum.map_join(ctx.cargo, "\n", fn p ->
        "\"" <> p["name"] <> "\" = { path = " <> JSON.encode!(p["root"]) <> " }"
      end)

    manifest = """
    [package]
    name = "snakepit-foundation-external"
    version = "0.0.0"
    edition = "2021"
    publish = false
    [workspace]
    [dependencies]
    snakepit-guest = { version = "=2.0.0", features = ["tls"] }
    snakepit-wire = "=2.0.0"
    snakebridge-guest = "=2.0.0"
    serde_json = "1"
    serde = "1"
    sha2 = "0.10"
    libc = "0.2"
    [target.'cfg(windows)'.dependencies]
    windows-sys = { version = "0.61", features = ["Win32_Foundation", "Win32_System_Pipes", "Win32_System_IO", "Win32_System_Threading", "Win32_Storage_FileSystem", "Win32_Security"] }
    [patch.crates-io]
    #{patch}
    """

    File.write!(Path.join(root, "Cargo.toml"), manifest)
    cargo_home = Path.join(ctx.root, "cargo-home")
    File.mkdir!(cargo_home)

    Files.copy_tree!(
      Path.join(ctx.capsule, "cargo-home/registry"),
      Path.join(cargo_home, "registry")
    )

    env = [{"CARGO_HOME", cargo_home}, {"RUSTC", ctx.host["tools"]["rustc"]} | ctx.env]
    cargo = ctx.host["tools"]["cargo"]
    cargo_command!(ctx, cargo, ["generate-lockfile", "--offline"], root, env)

    {raw, _} =
      cargo_command!(
        ctx,
        cargo,
        ["metadata", "--offline", "--locked", "--format-version", "1"],
        root,
        env
      )

    metadata = Files.json(raw)

    for p <- ctx.cargo do
      [resolved] = Enum.filter(metadata["packages"], &(&1["name"] == p["name"]))

      unless resolved["version"] == "2.0.0" and resolved["source"] == nil and
               Path.expand(resolved["manifest_path"]) == Path.join(p["root"], "Cargo.toml"),
             do: Files.fail("SDK consumer escaped verified extraction")
    end

    File.write!(Path.join(ctx.root, "rust-metadata.json"), raw)

    Enum.map([{"default", nil}, {"observed", "--cfg snakepit_qualification"}], fn {name, flags} ->
      target = Path.join(ctx.root, "rust-" <> name)

      cargo_command!(
        ctx,
        cargo,
        ["build", "--offline", "--locked", "--target", ctx.target, "--target-dir", target],
        root,
        [{"RUSTFLAGS", flags} | Enum.reject(env, &(elem(&1, 0) == "RUSTFLAGS"))]
      )

      Path.join([
        target,
        ctx.target,
        "debug",
        "snakepit-foundation-external" <>
          if(match?({:win32, _}, :os.type()), do: ".exe", else: "")
      ])
    end)
    |> List.to_tuple()
  end

  defp cargo_command!(ctx, cargo, args, cwd, env) do
    native_command!(ctx, cargo, args, cwd, env, 600_000)
  end

  defp native_command!(ctx, program, args, cwd, env, timeout_ms \\ 1_800_000) do
    Command.run!(program, args, cwd, env, ctx.logs, timeout_ms)
  end

  def credentials(ctx, root) do
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    openssl = ctx.host["tools"]["openssl"]
    run = fn args -> native_command!(ctx, openssl, args, root, ctx.env, 60_000) end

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

    for {name, identity} <- [
          {"service", "foundation.service.invalid"},
          {"controller", "foundation.controller.invalid"},
          {"other", "other.controller.invalid"}
        ] do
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
        Integer.to_string(Enum.find_index(~w(service controller other), &(&1 == name)) + 1),
        "-days",
        "1",
        "-extfile",
        name <> ".ext",
        "-out",
        name <> ".pem"
      ])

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
    for p <- Path.wildcard(Path.join(root, "*.key*")), do: File.chmod!(p, 0o600)
    root
  end

  @native_tls ~w(mutual_authentication_and_buffered_plaintext identity_alpn_and_untrusted_chain_refuse candidate_limit_and_original_readiness partial_frame_and_nonreading_write_preserve_end preexpired_operations_do_not_write_a_prefix stale_socket_and_close_do_not_wait_for_peer wrong_role_is_refused_before_acquisition)
  @native_local ~w(actual_local_carrier_histories native_local_cancellation_cuts native_local_independent_sibling native_local_frame_bounds)

  @doc "Build and sign the finite native transport fixtures once for the actual selected target."
  def prepare_native_transports!(ctx) do
    prepared =
      Map.new([:tls, :local], fn kind -> {kind, prepare_native_transport!(ctx, kind)} end)

    Map.put(ctx, :native_transports, prepared)
  end

  defp prepare_native_transport!(ctx, kind) do
    root = Path.join(ctx.root, "native-" <> Atom.to_string(kind))
    Files.fresh!(root)
    owner = %{ctx | root: root, logs: Path.join(root, "commands")}
    repository = Path.expand("../../../../..", __DIR__)
    target = Path.join(root, "target")
    pki = if kind == :tls, do: credentials(owner, Path.join(root, "private"))

    special = [
      {"CARGO_HOME", Path.join(ctx.root, "cargo-home")},
      {"RUSTC", ctx.host["tools"]["rustc"]},
      {"RUSTFLAGS", if(kind == :tls, do: "--cfg snakepit_tls_qualification")},
      {"SNAKEPIT_TLS_QUALIFICATION_INPUT", pki},
      {"SNAKEPIT_LOCAL_DESCRIPTOR_ISOLATED", nil}
    ]

    keys = Enum.map(special, &elem(&1, 0))
    env = special ++ Enum.reject(ctx.env, &(elem(&1, 0) in keys))

    native =
      Snakepit.Qualification.NativeTarget.observation!(
        root,
        owner.logs,
        env,
        ctx.host["tools"]["python"]
      )

    true = Snakepit.Qualification.NativeTarget.classify!(native) == ctx.target

    selected =
      if kind == :tls,
        do: ["-p", "snakepit-guest", "--features", "tls", "--lib"],
        else: ["-p", "snakepit-local", "--test", "carrier"]

    arguments =
      [
        "test",
        "--manifest-path",
        "native/Cargo.toml",
        "--offline",
        "--locked",
        "--target",
        ctx.target,
        "--target-dir",
        target
      ] ++
        selected ++
        ["--no-run", "--message-format", "json", "--color", "never"]

    {raw, build} = cargo_command!(owner, ctx.host["tools"]["cargo"], arguments, repository, env)

    artifacts =
      raw
      |> String.split("\n", trim: true)
      |> Enum.map(&Files.json/1)
      |> Enum.filter(&(&1["reason"] == "compiler-artifact" and is_binary(&1["executable"])))

    test_name = if kind == :tls, do: "snakepit_guest", else: "carrier"

    [test] =
      Enum.filter(
        artifacts,
        &(&1["target"]["name"] == test_name and &1["profile"]["test"] == true)
      )

    executable = test["executable"]

    helper =
      if kind == :local do
        [binary] =
          Enum.filter(
            artifacts,
            &(&1["target"]["name"] == "snakepit-local" and &1["profile"]["test"] == false)
          )

        binary["executable"]
      end

    paths = Enum.reject([helper, executable], &is_nil/1)

    for path <- paths,
        do: true = Files.within!(target, Path.relative_to(path, target)) == Path.expand(path)

    signatures =
      if kind == :tls,
        do: Snakepit.Qualification.Signing.native_tls!(owner, executable),
        else: Snakepit.Qualification.Signing.native_local!(owner, helper, executable)

    binaries = Enum.map(paths, &Files.artifact/1)
    {listed, listing} = cargo_command!(owner, executable, ["--list"], root, env)

    names =
      listed
      |> String.split("\n", trim: true)
      |> Enum.filter(&String.ends_with?(&1, ": test"))
      |> Enum.map(&String.trim_trailing(&1, ": test"))

    required =
      if kind == :tls,
        do: Enum.map(@native_tls, &("tls::native_histories::native_tls_" <> &1)),
        else: @native_local

    unless Enum.all?(required, fn name -> Enum.count(names, &(&1 == name)) == 1 end) and
             (kind == :tls or Enum.sort(names) == Enum.sort(required)),
           do: Files.fail("native transport history inventory differs")

    source =
      Path.join(
        repository,
        if(kind == :tls,
          do: "native/crates/guest/src/tls_histories.rs",
          else: "native/crates/local/tests/carrier.rs"
        )
      )

    prepared = %{
      root: root,
      env: env,
      pki: pki,
      executable: executable,
      binaries: binaries,
      build: build,
      listing: listing,
      signatures: signatures,
      native: native,
      source: Files.artifact(source),
      producer: Files.artifact(__ENV__.file)
    }

    Files.write_json(Path.join(root, "prepared.json"), %{
      "schema" => "snakepit.native-transport-preparation/1",
      "kind" => Atom.to_string(kind),
      "target" => ctx.target,
      "native_machine" => native,
      "executables" => binaries,
      "source" => prepared.source,
      "producer" => prepared.producer,
      "build" => build,
      "listing" => listing,
      "signatures" => signatures,
      "required_histories" => required
    })

    prepared
  end

  @doc false
  def native_tls!(ctx, history) when history in @native_tls,
    do: native_history!(ctx, :tls, "tls::native_histories::native_tls_" <> history)

  @doc false
  def native_local!(ctx, history) when history in @native_local,
    do: native_history!(ctx, :local, history)

  defp native_history!(ctx, kind, history) do
    prepared = Map.fetch!(ctx.native_transports, kind)
    Enum.each(prepared.binaries, &Files.verify_artifact!/1)
    Files.verify_artifact!(prepared.source)
    Files.verify_artifact!(prepared.producer)
    root = Path.join(prepared.root, "history-" <> List.last(String.split(history, "::")))
    Files.fresh!(root)
    owner = %{ctx | root: root, logs: Path.join(root, "commands")}

    {stdout, execution} =
      cargo_command!(
        owner,
        prepared.executable,
        [history, "--exact", "--nocapture"],
        root,
        prepared.env
      )

    unless String.contains?(stdout, "test " <> history <> " ... ok") and
             Regex.match?(~r/test result: ok\. 1 passed; 0 failed; 0 ignored;/, stdout),
           do:
             Files.fail("actual native transport history did not execute its required assertion")

    Enum.each(prepared.binaries, &Files.verify_artifact!/1)

    receipt = %{
      "schema" => "snakepit.native-transport-history/1",
      "kind" => Atom.to_string(kind),
      "history" => history,
      "target" => ctx.target,
      "executables" => prepared.binaries,
      "preparation" => Files.artifact(Path.join(prepared.root, "prepared.json")),
      "execution" => execution,
      "state" => "executed_passed",
      "original_workers_joined" => true
    }

    Files.write_json(Path.join(root, "result.json"), receipt)
    receipt
  end

  @doc false
  def cleanup_native_transports!(ctx) do
    # No missing/failed history discards private inputs or outstanding ownership.
    # A successful native suite has joined every original helper and thread.
    for {kind, prepared} <- ctx.native_transports, is_binary(prepared.pki) do
      required =
        if kind == :tls, do: Enum.map(@native_tls, &("native_tls_" <> &1)), else: @native_local

      if Enum.all?(required, fn name ->
           path = Path.join([prepared.root, "history-" <> name, "result.json"])
           File.regular?(path) and Files.read_json(path)["state"] == "executed_passed"
         end),
         do: File.rm_rf!(prepared.pki)
    end

    :ok
  end

  def descriptor do
    limits =
      GuestMessage.limits()
      |> Map.merge(%{"payload_handles" => 0, "live_handles" => 0, "scopes" => 0})

    %{
      "release_id" => String.duplicate("a", 64),
      "deployment_sha256" => String.duplicate("b", 64),
      "codec_version" => 3,
      "guest_protocol" => 4,
      "allowed_access_profiles" => ["constrained_service"],
      "capabilities" => %{"copied" => true, "serial" => true, "scoped_buffer" => false},
      "supported_limits" => limits,
      "configured_hard_ms" => 120_000,
      "session_principal_policy_ref" => "foundation-controller"
    }
  end

  def start(ctx, language, opts \\ []) do
    ServiceOwner.ensure_capacity!()
    root = Path.join(ctx.root, "case-" <> id())
    File.mkdir!(root)
    pki = credentials(ctx, Path.join(root, "private"))
    config = service_config(ctx, pki, root, language, opts)
    path = Path.join(root, "config.json")
    Files.write_json(path, config)
    observed = Keyword.get(opts, :observer, "ready")

    {program, args} =
      case language do
        :python ->
          {ctx.python, ["-I", "-B", Path.join(ctx.root, "python_service.py"), path]}

        :rust ->
          {if(Keyword.get(opts, :default, false), do: ctx.rust, else: ctx.rust_observed), [path]}
      end

    Files.verify_artifact!(Map.fetch!(ctx.executables, program))
    Snakepit.Qualification.Signing.verify_build!(ctx.signatures, ctx.target, ctx.logs)
    # Configuration/PKI preparation is complete before admission of the one
    # physical service owner. Its original readiness end includes Port.open and
    # the actual PRDY event; it is never reset after delayed native acquisition.
    owner =
      ServiceOwner.start!(
        program,
        args,
        root,
        ctx.env,
        ctx.inputs["readiness_ms"],
        ctx.inputs["hard_ms"]
      )

    service = %{
      owner: owner,
      pid: owner.pid,
      root: root,
      pki: pki,
      journal: config["journal"],
      config: config,
      deadline: owner.deadline,
      ctx: ctx,
      language: language,
      selected_port: nil,
      started: owner.started
    }

    if observed == "ready" and config["transport"]["role"] == "accept" do
      {<<"PRDY", selected::16>>, service} = read(service, 6)
      unless selected in 1..65535, do: Files.fail("listener was not actually bound")
      %{service | selected_port: selected}
    else
      service
    end
  end

  defp service_config(ctx, pki, root, language, opts) do
    role = Keyword.get(opts, :role, "accept")

    common = %{
      "role" => role,
      "port" => Keyword.get(opts, :port, 0),
      "peer_name" => "foundation.controller.invalid",
      "principal_policies" => %{"foundation-controller" => @principal}
    }

    transport =
      if language == :python do
        Map.merge(common, %{
          "kind" => "tls",
          "bind_address" => if(role == "accept", do: ctx.inputs["address"]),
          "advertised_host" => if(role == "accept", do: ctx.inputs["address"]),
          "endpoint_host" => if(role == "dial", do: ctx.inputs["address"]),
          "readiness_ms" => ctx.inputs["readiness_ms"],
          "connect_timeout_ms" => ctx.inputs["readiness_ms"],
          "handshake_timeout_ms" => ctx.inputs["readiness_ms"],
          "cleanup_ms" => 8000,
          "credentials" => %{
            "certificate" => Path.join(pki, "service.pem"),
            "private_key" => Path.join(pki, "service.key"),
            "trust_roots" => Path.join(pki, "ca.pem")
          }
        })
      else
        Map.merge(common, %{
          "address" => ctx.inputs["address"],
          "readiness_ms" => ctx.inputs["readiness_ms"],
          "certificate_der" => Path.join(pki, "service.der"),
          "private_key_der" => Path.join(pki, "service.key.der"),
          "trust_der" => Path.join(pki, "ca.der"),
          "peer_leaf_sha256" => Files.sha(Files.read(Path.join(pki, "controller.der")))
        })
      end

    %{
      "descriptor" => descriptor(),
      "transport" => transport,
      "journal" => Path.join(root, "effects.jsonl"),
      "repeat" => Keyword.get(opts, :repeat, true),
      "repeat_active" => Keyword.get(opts, :repeat_active, true),
      "cleanup" => Keyword.get(opts, :cleanup, "complete"),
      "observe" => Keyword.get(opts, :observer, "ready"),
      "factory_failure" => Keyword.get(opts, :factory_failure, false)
    }
  end

  def channel(service, opts \\ []) do
    {:carrier, Snakepit.Carrier.TLS,
     %{
       role: :dial,
       bind_address: nil,
       advertised_host: nil,
       endpoint_host: service.ctx.inputs["address"],
       port: service.selected_port,
       peer_name: Keyword.get(opts, :peer_name, "foundation.service.invalid"),
       credential_ref: Keyword.get(opts, :credential, "controller"),
       trust_ref: "fixture",
       connect_timeout_ms: service.ctx.inputs["readiness_ms"],
       handshake_timeout_ms: service.ctx.inputs["readiness_ms"]
     }}
  end

  def transport_config(service) do
    credentials =
      Map.new(~w(controller other), fn name ->
        {name,
         %{
           certfile: Path.join(service.pki, name <> ".pem"),
           keyfile: Path.join(service.pki, name <> ".key")
         }}
      end)

    %{
      credentials: credentials,
      trust: %{"fixture" => %{cacertfile: Path.join(service.pki, "ca.pem")}}
    }
  end

  def profile(service, opts \\ []) do
    desc = descriptor()

    %{
      id: Keyword.get(opts, :id, "foundation-" <> id()),
      release: desc["release_id"],
      digest: desc["deployment_sha256"],
      handler: Map.drop(desc, ~w(release_id deployment_sha256 codec_version guest_protocol)),
      principal: @principal,
      access_profile: "constrained_service",
      catalog: nil,
      grant_ms: Keyword.get(opts, :grant_ms, service.ctx.inputs["grant_ms"]),
      hard_ms: service.ctx.inputs["hard_ms"],
      reserve_ms: service.ctx.inputs["cleanup_reserve_ms"],
      interaction: :managed
    }
  end

  def endpoint(service, opts \\ []) do
    profile = profile(service, opts)

    policy = fn request, authority, access ->
      if access.principal == principal() and access.dispatch.namespace == "app.foundation/1" and
           access.dispatch.name in ~w(echo hold fail invalid) and request.scope == nil do
        {:ok,
         %Admission.Evidence{
           authority: authority,
           deployment_id: profile.id,
           bindings: %{},
           isolation: :external
         },
         %Admission.Grant{
           authority: authority,
           deployment_id: profile.id,
           request: request,
           access: access
         }}
      else
        {:error, Error.new(:admission_denied)}
      end
    end

    Endpoint.prepare_options(
      id: profile.id,
      authority_id: "foundation-controller",
      binding: Snakepit.Binding.Guest,
      binding_options: %{
        profile: profile,
        channel: channel(service, opts),
        transport_config: transport_config(service),
        operations: %{"app.foundation/1" => true}
      },
      admission_mode: :constrained_service,
      admission_policy: policy,
      principal_resolver: fn _ -> {:ok, principal()} end,
      telemetry_sink: Keyword.get(opts, :telemetry_sink)
    )
    |> Endpoint.start_link()
  end

  @doc false
  def refused_endpoint!(service, opts \\ [], application \\ :complete) do
    # Endpoint.start_link returns a visible unready owner, not a connection
    # error. Preserve it until the original callback/Session/carrier retire;
    # merely matching a tuple or killing this PID would lose the witness.
    {:ok, endpoint} = endpoint(service, opts)
    {:ok, token, ^endpoint, _} = Endpoint.subscribe(endpoint, self())
    state = :sys.get_state(endpoint)
    generation = state.connection_generation
    observed = make_ref()

    trace = fn observer, event, _ ->
      if match?({:noreply, _}, event), do: send(observer, observed)
      observer
    end

    # Binding's waiter and the original admission owner receive separate DOWN
    # signals. A task's retirement is not causal evidence that this owner has
    # consumed its signal, so observe that original owner before reading it.
    :ok = :sys.install(generation.owner, {trace, self()})
    ending = now() + 8000

    ownership =
      try do
        finish_refusal!(endpoint, token, ending)
        finish_original_session!(generation, observed, ending)
      after
        if Process.alive?(generation.owner), do: :sys.remove(generation.owner, trace)
      end

    unless ownership.physical_unresolved == 0 and
             ((application == :complete and ownership.charged == 0) or
                (application == :retained and ownership.charged == 1)),
           do:
             Files.fail(
               "refused attached Session retirement differs from its original obligation"
             )

    # A retained application obligation is intentionally not released here. Its
    # fixture must observe that original external service's actual final exit
    # through ServiceOwner before another native case can start.
    :ok = GenServer.stop(endpoint)
    :ok
  end

  defp finish_original_session!(generation, observed, deadline) do
    ownership = Snakepit.Worker.Endpoint.Connections.snapshot(generation)

    if ownership.physical_unresolved == 0 do
      ownership
    else
      receive do
        ^observed -> finish_original_session!(generation, observed, deadline)
      after
        max(0, deadline - now()) ->
          Files.fail("original refused Session disposal remains unresolved")
      end
    end
  end

  defp finish_refusal!(endpoint, token, deadline) do
    status = Endpoint.status(endpoint)

    cond do
      status.eligibility in [:ready, :warming] ->
        Files.fail("refused peer became ready")

      status.pending_effects.connect == 0 and status.pending_effects.disconnect == 0 ->
        :ok

      true ->
        receive do
          {:snakepit_eligibility, ^token, _} -> finish_refusal!(endpoint, token, deadline)
        after
          max(0, deadline - now()) ->
            Files.fail("original refused Endpoint resources did not retire")
        end
    end
  end

  def request(name, value \\ nil, budget \\ 1000) do
    %Snakepit.Core.Request{
      request_id: id(),
      attempt_id: id(),
      trace: %Snakepit.Core.Trace{trace_id: id(), span_id: id(8)},
      budget_ms: budget,
      operation: %Snakepit.Core.Operation{
        namespace: "app.foundation/1",
        name: name,
        payload: value
      }
    }
  end

  def read(service, count, end_at \\ nil) when count in 0..@limit do
    ending = end_at || service.deadline
    {ServiceOwner.read!(service.owner, count, ending), service}
  end

  def effect(service, end_at) do
    {"PEFX", service} = read(service, 4, end_at)
    records = history(service)

    unless Enum.count(records, &(&1["kind"] == "effect")) == 1,
      do: Files.fail("no independent exactly-once effect receipt")

    service
  end

  def release_effect(service), do: ServiceOwner.write!(service.owner, "R")

  def done(service, end_at \\ nil) do
    end_at = end_at || now() + 12_000
    {<<"PDON", size::32>>, service} = read(service, 8, end_at)
    unless size in 1..4096, do: Files.fail("invalid termination receipt size")
    {bytes, service} = read(service, size, end_at)
    result = Files.json(bytes)

    unless Snakepit.Core.GuestSession.cleanup?(result["cleanup"]),
      do: Files.fail("invalid actual SDK cleanup receipt")

    {result, service}
  end

  def owner_alive?(service), do: ServiceOwner.pending?(service.owner)
  def finish(service), do: ServiceOwner.finish!(service.owner)

  def history(service) do
    if File.exists?(service.journal),
      do:
        service.journal
        |> Files.read()
        |> String.split("\n", trim: true)
        |> Enum.map(&Files.json/1),
      else: []
  end

  def cleanup(service) do
    case ServiceOwner.cleanup(service.owner) do
      :retired ->
        File.rm_rf!(service.pki)
        :ok

      {:unresolved, audit} ->
        {:unresolved, %{owner: audit, configuration: service.root, credentials: service.pki}}
    end
  end
end
