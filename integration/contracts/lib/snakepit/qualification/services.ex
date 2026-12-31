defmodule Snakepit.Qualification.Services do
  @moduledoc "Actual fresh external SDK processes, consuming only verified extracted packages."
  alias Snakepit.Qualification.Packages.{Files, Command}
  alias Snakepit.Core.{Admission, Error, GuestMessage, Principal}
  alias Snakepit.Worker.Endpoint
  @fixtures Path.expand("../../../fixtures/foundation", __DIR__)
  @principal %{"kind" => "authenticated", "subject" => "foundation-controller", "tenant" => nil, "delegation_id" => nil}
  @limit 65_536
  def now, do: System.monotonic_time(:millisecond)
  def id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
  def principal, do: %Principal{kind: :authenticated, subject: "foundation-controller"}

  def prepare(host, output) do
    Files.fresh!(output)
    inputs = Files.read_json(host["fixture_inputs"])
    Files.keys!(inputs, ~w(schema address readiness_ms grant_ms hard_ms cleanup_reserve_ms))
    unless inputs["schema"] == "snakepit.foundation.fixtures/1" and
      match?({:ok, _, _}, Snakepit.Carrier.TLS.numeric(inputs["address"])) and
      inputs["readiness_ms"] in 1000..10_000 and inputs["grant_ms"] in 1000..60_000 and
      inputs["hard_ms"] in 1000..120_000 and inputs["cleanup_reserve_ms"] in 1..500 and
      inputs["grant_ms"] > inputs["cleanup_reserve_ms"], do: Files.fail("invalid finite service fixture inputs")
    pkg = host["packages"]
    cargo = Snakepit.Qualification.Packages.verified_cargo_artifacts!(pkg["artifacts"], pkg["results"])
    original = Files.read_json(pkg["artifacts"])
    capsule = Path.dirname(Path.expand(pkg["artifacts"]))
    artifacts = rebase(original, original["root"], capsule)
    Files.verify_inventory!(Path.join(capsule, "cargo-home/registry"), artifacts["cargo_registry"])
    Enum.each(artifacts["runtime_wheels"], &Files.verify_artifact!/1)
    Files.verify_artifact!(artifacts["runtime_requirements"])
    ctx = %{root: output, host: host, inputs: inputs, logs: Path.join(output, "commands"),
      env: [{"PYTHONPATH", nil}, {"PYTHONHOME", nil}, {"PYTHONDONTWRITEBYTECODE", "1"},
        {"CARGO_NET_OFFLINE", "true"}, {"RUSTFLAGS", nil}, {"CARGO_ENCODED_RUSTFLAGS", nil}],
      target: host["target"], artifacts: artifacts, cargo: cargo, capsule: capsule}
    python = build_python(ctx)
    {rust, observed} = build_rust(ctx)
    for artifact <- cargo, do: Files.verify_inventory!(artifact["root"], artifact["inventory"])
    receipt = %{"schema" => "snakepit.foundation.service-build/1", "target" => ctx.target,
      "package_artifacts_sha256" => Files.sha(Files.read(pkg["artifacts"])),
      "source" => Files.inventory(@fixtures), "python" => %{"executable" => python, "source" => "verified installed wheel runtime; actual command receipts"},
      "rust_default" => Files.artifact(rust), "rust_observed" => Files.artifact(observed),
      "observation_cfg" => "snakepit_qualification; actual bound-port observation only",
      "default_positive" => "DIST-C05 verified installed Cargo consumer is required independently"}
    Files.write_json(Path.join(output, "build.json"), receipt)
    Map.merge(ctx, %{python: python, rust: rust, rust_observed: observed})
  end

  defp rebase(value, old, new) when is_binary(value) do
    cond do value == old -> new; String.starts_with?(value, old <> "/") -> new <> String.replace_prefix(value, old, ""); true -> value end
  end
  defp rebase(value, old, new) when is_list(value), do: Enum.map(value, &rebase(&1, old, new))
  defp rebase(value, old, new) when is_map(value), do: Map.new(value, fn {k, v} -> {k, rebase(v, old, new)} end)
  defp rebase(value, _, _), do: value
  defp python_path(root), do: Path.join(root, if(match?({:win32, _}, :os.type()), do: "Scripts/python.exe", else: "bin/python"))
  defp build_python(ctx) do
    wheels = Path.join(ctx.root, "wheels"); File.mkdir!(wheels)
    packages = ctx.artifacts["artifacts"]["python"]
    unless Enum.sort(Enum.map(packages, & &1["name"])) == ~w(snakebridge-guest snakepit-guest), do: Files.fail("exact Python SDK set required")
    for p <- packages do
      Files.verify_artifact!(p["wheel"])
      Files.verify_inventory!(p["root"], p["inventory"])
    end
    for a <- Enum.map(packages, & &1["wheel"]) ++ ctx.artifacts["runtime_wheels"] do
      File.cp!(a["path"], Path.join(wheels, Path.basename(a["path"])))
    end
    requirements = Path.join(ctx.root, "requirements.txt")
    File.write!(requirements, [Enum.map(packages, &(&1["name"] <> "==2.0.0 --hash=sha256:" <> &1["wheel"]["sha256"] <> "\n")),
      Files.read(ctx.artifacts["runtime_requirements"]["path"])])
    runtime = Path.join(ctx.root, "python-runtime")
    Command.run!(ctx.host["tools"]["python"], ["-m", "venv", runtime], ctx.root, ctx.env, ctx.logs)
    interpreter = python_path(runtime)
    Command.run!(interpreter, ["-m", "pip", "install", "--no-index", "--find-links", wheels,
      "--require-hashes", "-r", requirements], ctx.root, ctx.env, ctx.logs)
    Command.run!(interpreter, ["-I", "-c", "import pathlib,sys,snakepit_guest; assert sys.version_info >= (3,13); assert pathlib.Path(snakepit_guest.__file__).is_relative_to(pathlib.Path(sys.prefix)); print(sys.version)"] , ctx.root, ctx.env, ctx.logs)
    File.cp!(Path.join(@fixtures, "python_service.py"), Path.join(ctx.root, "python_service.py"))
    interpreter
  end
  defp build_rust(ctx) do
    root = Path.join(ctx.root, "rust-consumer"); File.mkdir!(root); File.mkdir!(Path.join(root, "src"))
    File.cp!(Path.join(@fixtures, "rust_service.rs"), Path.join(root, "src/main.rs"))
    patch = Enum.map_join(ctx.cargo, "\n", fn p -> "\"" <> p["name"] <> "\" = { path = " <> JSON.encode!(p["root"]) <> " }" end)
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
    libc = "0.2"
    [target.'cfg(windows)'.dependencies]
    windows-sys = { version = "0.61", features = ["Win32_Foundation", "Win32_System_Pipes", "Win32_System_IO", "Win32_Storage_FileSystem", "Win32_Security"] }
    [patch.crates-io]
    #{patch}
    """
    File.write!(Path.join(root, "Cargo.toml"), manifest)
    cargo_home = Path.join(ctx.root, "cargo-home"); File.mkdir!(cargo_home)
    Files.copy_tree!(Path.join(ctx.capsule, "cargo-home/registry"), Path.join(cargo_home, "registry"))
    env = [{"CARGO_HOME", cargo_home}, {"RUSTC", ctx.host["tools"]["rustc"]} | ctx.env]
    cargo = ctx.host["tools"]["cargo"]
    Command.run!(cargo, ["generate-lockfile", "--offline"], root, env, ctx.logs)
    {raw, _} = Command.run!(cargo, ["metadata", "--offline", "--locked", "--format-version", "1"], root, env, ctx.logs)
    metadata = Files.json(raw)
    for p <- ctx.cargo do
      [resolved] = Enum.filter(metadata["packages"], &(&1["name"] == p["name"]))
      unless resolved["version"] == "2.0.0" and resolved["source"] == nil and
        Path.expand(resolved["manifest_path"]) == Path.join(p["root"], "Cargo.toml"), do: Files.fail("SDK consumer escaped verified extraction")
    end
    File.write!(Path.join(ctx.root, "rust-metadata.json"), raw)
    Enum.map([{"default", nil}, {"observed", "--cfg snakepit_qualification"}], fn {name, flags} ->
      target = Path.join(ctx.root, "rust-" <> name)
      Command.run!(cargo, ["build", "--offline", "--locked", "--target", ctx.target, "--target-dir", target], root,
        [{"RUSTFLAGS", flags} | Enum.reject(env, &(elem(&1, 0) == "RUSTFLAGS"))], ctx.logs)
      Path.join([target, ctx.target, "debug", "snakepit-foundation-external" <> if(match?({:win32, _}, :os.type()), do: ".exe", else: "")])
    end) |> List.to_tuple()
  end

  def credentials(ctx, root) do
    File.mkdir!(root); File.chmod!(root, 0o700)
    openssl = ctx.host["tools"]["openssl"]
    run = fn args -> Command.run!(openssl, args, root, ctx.env, ctx.logs, 60_000) end
    run.(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=foundation-private-test-ca", "-keyout", "ca.key", "-out", "ca.pem"])
    for {name, identity} <- [{"service", "foundation.service.invalid"}, {"controller", "foundation.controller.invalid"}, {"other", "other.controller.invalid"}] do
      File.write!(Path.join(root, name <> ".ext"), "basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=DNS:" <> identity <> "\n")
      run.(["req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=" <> identity, "-keyout", name <> ".key", "-out", name <> ".csr"])
      run.(["x509", "-req", "-in", name <> ".csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-set_serial", Integer.to_string(Enum.find_index(~w(service controller other), &(&1 == name)) + 1), "-days", "1", "-extfile", name <> ".ext", "-out", name <> ".pem"])
      run.(["x509", "-in", name <> ".pem", "-outform", "DER", "-out", name <> ".der"])
      run.(["pkcs8", "-topk8", "-nocrypt", "-in", name <> ".key", "-outform", "DER", "-out", name <> ".key.der"])
    end
    run.(["x509", "-in", "ca.pem", "-outform", "DER", "-out", "ca.der"])
    for p <- Path.wildcard(Path.join(root, "*.key*")), do: File.chmod!(p, 0o600)
    root
  end

  def descriptor do
    limits = GuestMessage.limits() |> Map.merge(%{"payload_handles" => 0, "live_handles" => 0, "scopes" => 0})
    %{"release_id" => String.duplicate("a", 64), "deployment_sha256" => String.duplicate("b", 64),
      "codec_version" => 3, "guest_protocol" => 4, "allowed_access_profiles" => ["constrained_service"],
      "capabilities" => %{"copied" => true, "serial" => true, "scoped_buffer" => false},
      "supported_limits" => limits, "configured_hard_ms" => 120_000,
      "session_principal_policy_ref" => "foundation-controller"}
  end
  def start(ctx, language, opts \\ []) do
    root = Path.join(ctx.root, "case-" <> id()); File.mkdir!(root)
    pki = credentials(ctx, Path.join(root, "private"))
    config = service_config(ctx, pki, root, language, opts)
    path = Path.join(root, "config.json"); Files.write_json(path, config)
    observed = Keyword.get(opts, :observer, "ready")
    {program, args} = case language do
      :python -> {ctx.python, ["-I", Path.join(ctx.root, "python_service.py"), path]}
      :rust -> {if(Keyword.get(opts, :default, false), do: ctx.rust, else: ctx.rust_observed), [path]}
    end
    options = [:binary, :exit_status, :use_stdio, :stderr_to_stdout, :hide,
      {:args, Enum.map(args, &String.to_charlist/1)}, {:cd, String.to_charlist(root)},
      {:env, Enum.map(ctx.env, fn {k, v} -> {String.to_charlist(k), if(v, do: String.to_charlist(v), else: false)} end)}]
    started = now(); port = Port.open({:spawn_executable, String.to_charlist(program)}, options)
    {:os_pid, pid} = Port.info(port, :os_pid)
    service = %{port: port, pid: pid, root: root, pki: pki, journal: config["journal"], config: config,
      buffer: "", deadline: started + ctx.inputs["readiness_ms"] + 1000, ctx: ctx, language: language,
      selected_port: nil, events: [], started: started, exit: nil}
    if observed == "ready" and config["transport"]["role"] == "accept" do
      {<<"PRDY", selected::16>>, service} = read(service, 6)
      unless selected in 1..65535, do: Files.fail("listener was not actually bound")
      %{service | selected_port: selected}
    else service end
  end
  defp service_config(ctx, pki, root, language, opts) do
    role = Keyword.get(opts, :role, "accept")
    common = %{"role" => role, "port" => Keyword.get(opts, :port, 0),
      "peer_name" => "foundation.controller.invalid", "principal_policies" => %{"foundation-controller" => @principal}}
    transport = if language == :python do
      Map.merge(common, %{"kind" => "tls", "bind_address" => if(role == "accept", do: ctx.inputs["address"]),
        "advertised_host" => if(role == "accept", do: ctx.inputs["address"]),
        "endpoint_host" => if(role == "dial", do: ctx.inputs["address"]),
        "readiness_ms" => ctx.inputs["readiness_ms"], "connect_timeout_ms" => ctx.inputs["readiness_ms"],
        "handshake_timeout_ms" => ctx.inputs["readiness_ms"], "cleanup_ms" => 8000,
        "credentials" => %{"certificate" => Path.join(pki, "service.pem"), "private_key" => Path.join(pki, "service.key"), "trust_roots" => Path.join(pki, "ca.pem")}})
    else
      Map.merge(common, %{"address" => ctx.inputs["address"], "readiness_ms" => ctx.inputs["readiness_ms"],
        "certificate_der" => Path.join(pki, "service.der"), "private_key_der" => Path.join(pki, "service.key.der"),
        "trust_der" => Path.join(pki, "ca.der"), "peer_leaf_sha256" => Files.sha(Files.read(Path.join(pki, "controller.der")))})
    end
    %{"descriptor" => descriptor(), "transport" => transport, "journal" => Path.join(root, "effects.jsonl"),
      "repeat" => Keyword.get(opts, :repeat, true), "repeat_active" => Keyword.get(opts, :repeat_active, true),
      "cleanup" => Keyword.get(opts, :cleanup, "complete"),
      "observe" => Keyword.get(opts, :observer, "ready"), "factory_failure" => Keyword.get(opts, :factory_failure, false)}
  end

  def channel(service, opts \\ []) do
    {:carrier, Snakepit.Carrier.TLS, %{role: :dial, bind_address: nil, advertised_host: nil,
      endpoint_host: service.ctx.inputs["address"], port: service.selected_port,
      peer_name: Keyword.get(opts, :peer_name, "foundation.service.invalid"), credential_ref: Keyword.get(opts, :credential, "controller"),
      trust_ref: "fixture", connect_timeout_ms: service.ctx.inputs["readiness_ms"], handshake_timeout_ms: service.ctx.inputs["readiness_ms"]}}
  end
  def transport_config(service) do
    credentials = Map.new(~w(controller other), fn name -> {name, %{certfile: Path.join(service.pki, name <> ".pem"), keyfile: Path.join(service.pki, name <> ".key")}} end)
    %{credentials: credentials, trust: %{"fixture" => %{cacertfile: Path.join(service.pki, "ca.pem")}}}
  end
  def profile(service, opts \\ []) do
    desc = descriptor()
    %{id: Keyword.get(opts, :id, "foundation-" <> id()), release: desc["release_id"], digest: desc["deployment_sha256"],
      handler: Map.drop(desc, ~w(release_id deployment_sha256 codec_version guest_protocol)),
      principal: @principal, access_profile: "constrained_service", catalog: nil,
      grant_ms: Keyword.get(opts, :grant_ms, service.ctx.inputs["grant_ms"]),
      hard_ms: service.ctx.inputs["hard_ms"], reserve_ms: service.ctx.inputs["cleanup_reserve_ms"], interaction: :managed}
  end
  def endpoint(service, opts \\ []) do
    profile = profile(service, opts)
    policy = fn request, authority, access ->
      if access.principal == principal() and access.dispatch.namespace == "app.foundation/1" and
        access.dispatch.name in ~w(echo hold fail invalid) and request.scope == nil do
        {:ok, %Admission.Evidence{authority: authority, deployment_id: profile.id, bindings: %{}, isolation: :external},
          %Admission.Grant{authority: authority, deployment_id: profile.id, request: request, access: access}}
      else {:error, Error.new(:admission_denied)} end
    end
    with {:ok, endpoint} <- Endpoint.start_link(id: profile.id, authority_id: "foundation-controller", binding: Snakepit.Binding.Guest,
      binding_options: %{profile: profile, channel: channel(service, opts), transport_config: transport_config(service),
        operations: %{"app.foundation/1" => true}}, admission_mode: :constrained_service,
      admission_policy: policy, principal_resolver: fn _ -> {:ok, principal()} end,
      telemetry_sink: Keyword.get(opts, :telemetry_sink)) do
      case Endpoint.await_ready(endpoint) do
        :ok -> {:ok, endpoint}
        error ->
          # Negative startup is not a retirement receipt. Observe the exact
          # charged connector and candidate cleanup before ending this fixture.
          {:ok, token, ^endpoint, _} = Endpoint.subscribe(endpoint, self())
          await_startup_retirement(endpoint, token, service.started + ctx_readiness(service) + 18_000)
          GenServer.stop(endpoint)
          error
      end
    end
  end
  defp ctx_readiness(service), do: service.ctx.inputs["readiness_ms"]
  defp await_startup_retirement(endpoint, token, end_at) do
    callbacks = Endpoint.status(endpoint).retained_callbacks
    if callbacks.startup or callbacks.disconnect != 0 do
      receive do
        {:snakepit_eligibility, ^token, _} -> await_startup_retirement(endpoint, token, end_at)
      after max(0, end_at - now()) -> Files.fail("original startup/connection owner remains unresolved") end
    else :ok end
  end
  def request(name, value \\ nil, budget \\ 1000) do
    %Snakepit.Core.Request{request_id: id(), attempt_id: id(), trace: %Snakepit.Core.Trace{trace_id: id(), span_id: id()}, budget_ms: budget,
      operation: %Snakepit.Core.Operation{namespace: "app.foundation/1", name: name, payload: value}}
  end
  def read(service, count, end_at \\ nil) when count in 0..@limit do
    end_at = end_at || service.deadline
    if byte_size(service.buffer) >= count do
      <<value::binary-size(count), rest::binary>> = service.buffer
      {value, %{service | buffer: rest}}
    else
      receive do
        {port, {:data, bytes}} when port == service.port ->
          if byte_size(service.buffer) + byte_size(bytes) > @limit, do: Files.fail("external fixture output exceeded bound")
          read(%{service | buffer: service.buffer <> bytes}, count, end_at)
        {port, {:exit_status, code}} when port == service.port -> Files.fail("external fixture exited before receipt: #{code}")
      after max(0, end_at - now()) -> Files.fail("external fixture receipt deadline expired") end
    end
  end
  def effect(service, end_at) do
    {"PEFX", service} = read(service, 4, end_at)
    records = history(service)
    unless Enum.count(records, &(&1["kind"] == "effect")) == 1, do: Files.fail("no independent exactly-once effect receipt")
    service
  end
  def release_effect(service), do: Port.command(service.port, "R")
  def done(service, end_at \\ nil) do
    end_at = end_at || now() + 12_000
    {<<"PDON", size::32>>, service} = read(service, 8, end_at)
    unless size in 1..4096, do: Files.fail("invalid termination receipt size")
    {bytes, service} = read(service, size, end_at)
    result = Files.json(bytes)
    unless Snakepit.Core.GuestSession.cleanup?(result["cleanup"]), do: Files.fail("invalid actual SDK cleanup receipt")
    {result, service}
  end
  def owner_alive?(service), do: match?({:os_pid, _}, Port.info(service.port, :os_pid))
  def finish(service) do
    unless owner_alive?(service), do: Files.fail("Endpoint retired an external owner or fixture exited prematurely")
    true = Port.command(service.port, "E")
    receive do
      {port, {:exit_status, 0}} when port == service.port -> :ok
      {port, {:data, bytes}} when port == service.port -> Files.fail("unexpected trailing owner output: #{inspect(bytes)}")
      {port, {:exit_status, code}} when port == service.port -> Files.fail("external owner exit #{code}")
    after 5000 -> Files.fail("external owner cessation unobserved") end
  end
  def history(service) do
    if File.exists?(service.journal), do: service.journal |> Files.read() |> String.split("\n", trim: true) |> Enum.map(&Files.json/1), else: []
  end
  def cleanup(service) do
    if Port.info(service.port), do: Port.close(service.port)
    File.rm_rf!(service.pki)
    :ok
  end
end
