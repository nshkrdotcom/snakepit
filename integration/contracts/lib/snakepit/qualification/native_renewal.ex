defmodule Snakepit.Qualification.NativeRenewal do
  @moduledoc "Actual held foreign calls joined to observed Sub native-control CHALLENGE/PONG."
  alias Snakepit.Qualification.Packages.Files
  alias Snakepit.Qualification.Services

  alias Snakepit.Core.{
    Admission,
    Error,
    GuestMessage,
    Operation,
    Outcome,
    Principal,
    Request,
    Trace
  }

  alias Snakepit.Worker.Guest
  @fixtures Path.expand("../../../fixtures/foundation", __DIR__)
  @targets ~w(x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu x86_64-pc-windows-msvc aarch64-pc-windows-msvc)
  defp now, do: System.monotonic_time(:millisecond)
  defp id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
  defp check(true, _), do: :ok
  defp check(_, reason), do: Files.fail(reason)

  defp left(deadline) do
    remaining = deadline - now()
    check(remaining > 0, "original native renewal fixture end elapsed; retain original owners")
    remaining
  end

  @doc "Build installed native guest fixtures and exact profile/configuration inputs on the selected native host."
  def prepare(host_manifest, specification, output) do
    host = Files.read_json(host_manifest)

    check(
      host["target"] in @targets and is_map(host["packages"]),
      "missing native package inputs"
    )

    Files.keys!(host["tools"], ~w(mix python cargo rustc openssl))

    for {_, tool} <- host["tools"] do
      check(is_binary(tool) and Path.type(tool) == :absolute, "absolute tool path required")
    end

    spec = Files.read_json(specification)

    Files.keys!(
      spec,
      ~w(schema bind_address barrier_address python_port rust_port containment native_lease_ms profile_prefix)
    )

    check(
      spec["schema"] == "snakepit.foundation.native-renewal.prepare/1" and
        spec["containment"] in ~w(group strong) and spec["native_lease_ms"] in 1000..5000 and
        is_integer(spec["python_port"]) and spec["python_port"] in 1..65535 and
        is_integer(spec["rust_port"]) and spec["rust_port"] in 1..65535 and
        spec["python_port"] != spec["rust_port"] and
        Snakepit.Core.Contract.id?(spec["profile_prefix"]),
      "invalid source-owned native renewal preparation"
    )

    Files.fresh!(output)

    machine =
      Snakepit.Qualification.NativeTarget.observation!(
        output,
        Path.join(output, "machine-commands"),
        [],
        host["tools"]["python"]
      )

    check(
      Snakepit.Qualification.NativeTarget.classify!(machine) == host["target"],
      "native fixture build host differs or is emulated"
    )

    Files.write_json(Path.join(output, "native-machine.json"), machine)
    {:ok, _, _} = Snakepit.Carrier.TLS.numeric(spec["barrier_address"])
    {:ok, _, _} = Snakepit.Carrier.TLS.numeric(spec["bind_address"], true)
    runtime = Services.prepare(host, Path.join(output, "installed"))
    build_path = Path.join(runtime.root, "build.json")
    build = Files.read_json(build_path)
    handoff = Path.join(output, "handoff")
    File.mkdir!(handoff)
    File.cp!(build_path, Path.join(handoff, "build.json"))
    Files.copy_tree!(runtime.logs, Path.join(handoff, "commands"))
    File.cp!(Path.join(output, "native-machine.json"), Path.join(handoff, "native-machine.json"))

    cases =
      for language <- ~w(python rust), into: %{} do
        config_path = Path.join(output, language <> "-config.json")

        config = %{
          "schema" => "snakepit.foundation.native-renewal.config/1",
          "descriptor" => Services.descriptor(),
          "principal" => principal_map(),
          "target" => host["target"],
          "barrier" => %{
            "address" => spec["barrier_address"],
            "port" => spec[language <> "_port"],
            "token" => Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
          }
        }

        Files.write_json(config_path, config)
        File.chmod!(config_path, 0o600)

        executable =
          if language == "python", do: runtime.python, else: build["rust_renewal"]["path"]

        argv =
          if language == "python",
            do: ["-I", Path.join(runtime.root, "native_renewal.py"), config_path],
            else: [config_path]

        profile = %{
          "executable" => executable,
          "executable_sha256" => Files.sha(Files.read(executable)),
          "cwd" => runtime.root,
          "env" =>
            if(System.get_env("SystemRoot"),
              do: [["SystemRoot", System.get_env("SystemRoot")]],
              else: []
            ),
          "allowed_argv" => [argv],
          "containment" => spec["containment"],
          "stdin" => "pipe",
          "allow_bootstrap" => true,
          "direct" => %{
            "lease_ms" => spec["native_lease_ms"],
            "stdout" => ["capture"],
            "stderr" => ["capture"],
            "overflow" => ["block"],
            "max_output_bytes" => 524_288,
            "max_retention_ms" => 10_000,
            "cancel_plans" => [[["interrupt", 2000], ["terminate", 5000], ["kill", 0]]],
            "allow_unbounded_workload" => true
          }
        }

        profile_path = Path.join(output, language <> "-profile.json")
        Files.write_json(profile_path, profile)
        config_copy = Path.join(handoff, language <> "-config.json")
        profile_copy = Path.join(handoff, language <> "-profile.json")

        binary_copy =
          Path.join(
            handoff,
            language <> "-executable" <> if(match?({:win32, _}, :os.type()), do: ".exe", else: "")
          )

        File.cp!(config_path, config_copy)
        File.chmod!(config_copy, 0o600)
        File.cp!(profile_path, profile_copy)
        File.cp!(executable, binary_copy)

        {language,
         %{
           "profile_id" => spec["profile_prefix"] <> "-" <> language,
           "argv" => argv,
           "bind_address" => spec["bind_address"],
           "config_copy" => config_copy,
           "profile_copy" => profile_copy,
           "build_receipt" => Path.join(handoff, "build.json"),
           "binary_copy" => Files.artifact(binary_copy)
         }}
      end

    result = %{
      "schema" => "snakepit.foundation.native-renewal.deployment/1",
      "root" => handoff,
      "target" => host["target"],
      "native_lease_ms" => spec["native_lease_ms"],
      "containment" => spec["containment"],
      "cases" => cases,
      "inventory" => Files.inventory(handoff)
    }

    Files.write_json(Path.join(handoff, "deployment.json"), result)
    result
  end

  @doc "Join a real copied native deployment with an explicitly approved controller route."
  def assemble(controller_specification, copied_deployment, output) do
    controller = Files.read_json(controller_specification)
    Files.keys!(controller, ~w(schema host route namespace))

    check(
      controller["schema"] == "snakepit.foundation.native-renewal.controller/1",
      "invalid explicit controller input"
    )

    deployment = Files.read_json(copied_deployment)
    Files.keys!(deployment, ~w(schema root target native_lease_ms containment cases inventory))

    check(
      deployment["schema"] == "snakepit.foundation.native-renewal.deployment/1",
      "invalid actual native deployment receipt"
    )

    root = Path.dirname(Path.expand(copied_deployment))
    actual = Files.inventory(root) |> Enum.reject(&(&1["path"] == "deployment.json"))
    check(actual == deployment["inventory"], "copied deployment payload differs")

    local_path = fn path ->
      check(
        is_binary(path) and String.starts_with?(path, deployment["root"] <> "/"),
        "deployment copy escaped original root"
      )

      result = root <> String.replace_prefix(path, deployment["root"], "")
      check(File.regular?(result), "actual copied deployment file is missing")
      result
    end

    cases =
      Map.new(deployment["cases"], fn {language, selected} ->
        paths =
          Map.new(~w(config_copy profile_copy build_receipt), &{&1, local_path.(selected[&1])})

        binary =
          Map.put(selected["binary_copy"], "path", local_path.(selected["binary_copy"]["path"]))

        Files.verify_artifact!(binary)
        {language, selected |> Map.merge(paths) |> Map.put("binary_copy", binary)}
      end)

    route = route(controller["route"])

    Enum.each(cases, fn {_, selected} ->
      check(
        route.profiles[selected["profile_id"]] == Files.sha(Files.read(selected["profile_copy"])),
        "approved agent route does not include the actual prepared profile bytes"
      )
    end)

    result = %{
      "schema" => "snakepit.foundation.native-renewal/1",
      "host" => controller["host"],
      "route" => controller["route"],
      "namespace" => controller["namespace"],
      "containment" => deployment["containment"],
      "native_lease_ms" => deployment["native_lease_ms"],
      "cases" => cases
    }

    check(
      Path.type(output) == :absolute and not File.exists?(output),
      "assembled input must be a fresh absolute file"
    )

    Files.write_json(output, result)
    File.chmod!(output, 0o600)
    result
  end

  def run(host, language, output) when language in ["python", "rust"] do
    check(
      System.get_env("SNAKEPIT_NATIVE_QUALIFICATION") == "1" and Mix.env() == :test,
      "Q19 requires the explicit native test graph and compiled observation hook"
    )

    Files.fresh!(output)
    inputs = Files.read_json(host["fixture_inputs"])
    Files.keys!(inputs, ~w(schema host route namespace containment native_lease_ms cases))

    check(
      inputs["schema"] == "snakepit.foundation.native-renewal/1" and
        inputs["containment"] in ~w(group strong) and inputs["native_lease_ms"] in 1000..5000,
      "invalid approved Remote Direct renewal fixture"
    )

    Files.keys!(inputs["cases"], ~w(python rust))
    selected = inputs["cases"][language]

    Files.keys!(
      selected,
      ~w(profile_id argv bind_address config_copy profile_copy build_receipt binary_copy)
    )

    config_raw = Files.read(selected["config_copy"], 65536)
    config = Files.json(config_raw)
    Files.keys!(config, ~w(schema descriptor principal barrier target))

    check(
      config["schema"] == "snakepit.foundation.native-renewal.config/1" and
        config["target"] in @targets and config["target"] == host["target"],
      "actual fixture target differs"
    )

    check(
      config["descriptor"] == Services.descriptor() and config["principal"] == principal_map(),
      "fixture static descriptor/principal differs from the source-owned programme"
    )

    Files.keys!(config["barrier"], ~w(address port token))
    barrier = config["barrier"]

    check(
      is_integer(barrier["port"]) and barrier["port"] in 1..65535 and
        is_binary(barrier["token"]) and Regex.match?(~r/\A[0-9a-f]{64}\z/, barrier["token"]),
      "invalid finite barrier"
    )

    {:ok, _, _} = Snakepit.Carrier.TLS.numeric(barrier["address"])
    {:ok, bind_address, _} = Snakepit.Carrier.TLS.numeric(selected["bind_address"], true)
    {:ok, namespace} = Base.decode16(inputs["namespace"], case: :lower)
    check(byte_size(namespace) == 16 and namespace != <<0::128>>, "invalid native namespace")
    route = route(inputs["route"])

    {:ok, client} =
      apply(SubRemote, :client, [
        [route: {:agent, inputs["host"]}, routes: %{inputs["host"] => route}]
      ])

    profile_raw = Files.read(selected["profile_copy"], 65536)
    profile = Files.json(profile_raw)

    check(
      route.profiles[selected["profile_id"]] == Files.sha(profile_raw) and
        selected["argv"] in profile["allowed_argv"] and profile["allow_bootstrap"] == true and
        profile["direct"]["lease_ms"] == inputs["native_lease_ms"] and profile["stdin"] == "pipe" and
        profile["containment"] == inputs["containment"],
      "approved agent profile does not pin this finite managed launch"
    )

    build = Files.read_json(selected["build_receipt"])

    Files.verify_inventory!(
      Path.join(Path.dirname(selected["build_receipt"]), "commands"),
      build["commands"]
    )

    machine =
      Files.read_json(Path.join(Path.dirname(selected["build_receipt"]), "native-machine.json"))

    check(
      Snakepit.Qualification.NativeTarget.classify!(machine) == host["target"],
      "recorded actual native build process differs or is emulated"
    )

    check(
      build["schema"] == "snakepit.foundation.service-build/1" and
        build["target"] == host["target"] and
        build["package_artifacts_sha256"] == Files.sha(Files.read(host["packages"]["artifacts"])),
      "renewal fixture build did not consume this exact verified SDK capsule"
    )

    Snakepit.Qualification.Signing.verify_build!(
      build["signatures"],
      host["target"],
      Path.join(Path.dirname(selected["build_receipt"]), "commands")
    )

    Files.verify_artifact!(selected["binary_copy"])
    expected_exe = profile["executable_sha256"]

    if String.ends_with?(host["target"], "-pc-windows-msvc") do
      signed_name = if language == "python", do: "python", else: "rust_renewal"
      signed = Enum.find(build["signatures"]["artifacts"], &(&1["name"] == signed_name))

      check(
        is_map(signed) and signed["artifact"]["sha256"] == expected_exe and
          signed["artifact"]["path"] == profile["executable"],
        "profile does not name the actual verified final signed bytes"
      )
    end

    check(
      selected["binary_copy"]["sha256"] == expected_exe,
      "actual executable copy differs from approved profile"
    )

    if language == "rust",
      do:
        check(
          build["rust_renewal"]["sha256"] == expected_exe,
          "Rust renewal executable has no exact build receipt"
        )

    if language == "python",
      do:
        check(
          build["python"]["sha256"] == expected_exe,
          "Python interpreter has no exact installed-runtime build receipt"
        )

    source_path =
      Path.join(@fixtures, "native_renewal." <> if(language == "python", do: "py", else: "rs"))

    expected_source = Files.sha(Files.read(source_path))

    check(
      build["renewal_sources"][language] == expected_source,
      "fixture source differs from actual built/provisioned source"
    )

    sdk = if language == "python", do: installed_python_files(host), else: nil

    {:ok, listener} =
      :gen_tcp.listen(barrier["port"], [
        :binary,
        active: false,
        packet: 4,
        packet_size: 4096,
        ip: bind_address,
        reuseaddr: false,
        backlog: 1
      ])

    journal = Path.join(output, "observations.jsonl")

    record(journal, %{
      "kind" => "listener_bound",
      "target" => host["target"],
      "language" => language,
      "config_sha256" => Files.sha(config_raw),
      "profile_sha256" => Files.sha(profile_raw),
      "source_sha256" => expected_source,
      "package_artifacts_sha256" => build["package_artifacts_sha256"]
    })

    worker = "native-renewal-" <> id()
    observer_key = {Snakepit.Sub.Binding, :native_lease_observer, worker}
    :persistent_term.put(observer_key, self())
    deadline = now() + 30_000

    settings = %{
      provider: Snakepit.Sub.Binding,
      client: client,
      namespace: namespace,
      profile: selected["profile_id"],
      containment: if(inputs["containment"] == "group", do: :group, else: :strong),
      guest_ttl_ms: 60_000
    }

    launch = launch_profile(worker, selected["argv"], profile["executable"])

    guest =
      case Snakepit.Direct.start_link(launch, settings) do
        {:ok, pid} ->
          pid

        other ->
          :gen_tcp.close(listener)
          :persistent_term.erase(observer_key)
          Files.fail("native fixture launch refused: #{inspect(other)}")
      end

    try do
      :ok = Guest.await_ready(guest, min(10_000, left(deadline)))
      {:ok, target, options} = Guest.context(guest)

      sid =
        receive do
          {:snakepit_native_owner, ^worker, ^namespace, sid} when byte_size(sid) == 16 ->
            left(deadline)
            sid
        after
          left(deadline) -> Files.fail("missing original Sub acquisition identity")
        end

      Process.put(
        {__MODULE__, worker},
        {Sub.Runtime.Session, :native_lease_observer, namespace, sid}
      )

      marker = id()

      request = %Request{
        request_id: id(),
        attempt_id: id(),
        trace: %Trace{
          trace_id: id(),
          span_id: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
        },
        budget_ms: min(25_000, left(deadline)),
        operation: %Operation{namespace: "app.native-renewal/1", name: "hold", payload: marker}
      }

      call = Task.async(fn -> Guest.invoke(target, request, options) end)
      call_monitor = Process.monitor(call.pid)
      {:ok, peer} = :gen_tcp.accept(listener, left(deadline))
      :ok = :gen_tcp.close(listener)

      try do
        {:ok, packet} = :gen_tcp.recv(peer, 0, left(deadline))
        left(deadline)
        entered = Files.json(packet)

        Files.keys!(
          entered,
          ~w(schema language target pid marker fence token source_sha256 executable_sha256 config_sha256 sdk_version interpreter sdk_files)
        )

        check(
          entered["schema"] == "snakepit.foundation.native-renewal.entered/1" and
            entered["language"] == language and
            entered["target"] == host["target"] and entered["token"] == barrier["token"] and
            entered["marker"] == marker and
            entered["source_sha256"] == expected_source and
            entered["executable_sha256"] == expected_exe and
            entered["config_sha256"] == Files.sha(config_raw) and
            entered["sdk_version"] == "0.15.0" and
            entered["sdk_files"] == sdk and is_integer(entered["pid"]) and entered["pid"] > 0 and
            GuestMessage.fence?(entered["fence"]) and entered["fence"]["worker_id"] == worker,
          "actual entered foreign receipt does not match its approved source/SDK/process/attempt"
        )

        if language == "python",
          do:
            check(
              Regex.match?(~r/\A3\.(?:1[3-9]|[2-9][0-9])\./, entered["interpreter"]),
              "remote Python is not 3.13+"
            )

        entered_at = now()
        :ok = :inet.setopts(peer, packet: 0)
        {:ok, handle} = apply(SubRemote, :lookup, [client, namespace, sid])
        {:ok, status} = apply(Sub, :status, [handle])

        check(
          status.pid == entered["pid"] and status.id == sid and
            status.incarnation == handle.incarnation and status.freshness == :authoritative,
          "entered foreign PID does not belong to the original acquired native identity"
        )

        {:ok, ^target, _} = Guest.context(guest)

        record(
          journal,
          Map.merge(Map.delete(entered, "token"), %{
            "kind" => "handler_entered",
            "observed_at" => entered_at
          })
        )

        {identity, challenge, pong} =
          await_pair(namespace, sid, inputs["host"], entered_at, deadline, nil, 0)

        check(
          identity.incarnation == handle.incarnation,
          "native proof changed original incarnation"
        )

        {:ok, ^target, _} = Guest.context(guest)

        check(
          pong.lease_remaining_ms in 1..inputs["native_lease_ms"],
          "native receipt widened configured lease"
        )

        record(journal, %{
          "kind" => "native_pair",
          "identity" => identity_json(identity),
          "challenge" => receipt_json(challenge),
          "pong" => receipt_json(pong)
        })

        # The actual foreign handler is still inside recv. No data traffic or
        # successful application response was available to produce this PONG.
        :ok = :gen_tcp.send(peer, "R")
        record(journal, %{"kind" => "handler_released", "observed_at" => now()})

        %Outcome{status: :completed, value: ^marker, error: nil} =
          Task.await(call, left(deadline))

        left(deadline)
        await_down(call.pid, call_monitor, deadline, "original invocation owner did not retire")
        guest_monitor = Process.monitor(guest)
        {:ok, %{cleanup: {:confirmed, actual}, containment_actual: actual}} = Guest.stop(guest)
        check(actual == settings.containment, "original native cleanup scope differs")

        await_down(
          guest,
          guest_monitor,
          deadline,
          "native cleanup reply preceded unresolved Guest owner"
        )

        record(journal, %{
          "kind" => "native_retired",
          "containment" => Atom.to_string(actual),
          "observed_at" => now()
        })

        report = %{
          "schema" => "snakepit.foundation.native-renewal.result/1",
          "state" => "executed_passed",
          "language" => language,
          "target" => host["target"],
          "native_identity" => identity_json(identity),
          "entered_before_challenge" => true,
          "pong_before_release" => true,
          "observations" => Files.artifact(journal)
        }

        left(deadline)
        Files.write_json(Path.join(output, "result.json"), report)
        report
      after
        :gen_tcp.send(peer, "R")
        :gen_tcp.close(peer)
      end
    after
      :gen_tcp.close(listener)

      if Process.alive?(guest),
        do:
          record(journal, %{
            "kind" => "failure_cleanup",
            "result" => inspect(Guest.stop(guest), limit: 8)
          })

      :persistent_term.erase(observer_key)

      case Process.delete({__MODULE__, worker}) do
        nil -> erase_native_key(worker, namespace)
        key -> :persistent_term.erase(key)
      end
    end
  end

  defp await_down(pid, monitor, deadline, message) do
    receive do
      {:DOWN, ^monitor, :process, ^pid, :normal} ->
        left(deadline)
        :ok

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        Files.fail(message <> ": " <> inspect(reason))
    after
      left(deadline) -> Files.fail(message)
    end
  end

  defp erase_native_key(worker, namespace) do
    receive do
      {:snakepit_native_owner, ^worker, ^namespace, sid} ->
        :persistent_term.erase({Sub.Runtime.Session, :native_lease_observer, namespace, sid})
    after
      0 -> :ok
    end
  end

  defp await_pair(_, _, _, _, _, _, 128),
    do: Files.fail("native observer exceeded its finite event budget")

  defp await_pair(namespace, sid, host, entered, deadline, pending, count) do
    receive do
      {:sub_native_lease,
       %{namespace: ^namespace, id: ^sid, host: ^host, mode: :remote_direct} = identity, phase,
       receipt} ->
        left(deadline)

        check(
          receipt.source == :native_control and is_integer(receipt.attachment_epoch) and
            receipt.attachment_epoch > 0,
          "native observation lacks original control identity"
        )

        cond do
          receipt.observed_at < entered ->
            await_pair(namespace, sid, host, entered, deadline, pending, count + 1)

          phase == :challenge and is_nil(pending) ->
            check(
              is_integer(receipt.response_end) and receipt.response_end > receipt.observed_at,
              "CHALLENGE has no original response end"
            )

            await_pair(namespace, sid, host, entered, deadline, {identity, receipt}, count + 1)

          phase == :pong and pending != nil ->
            {original, challenge} = pending

            check(
              identity === original and receipt.attachment_epoch == challenge.attachment_epoch and
                receipt.challenge_seq == challenge.challenge_seq and receipt.request != 0 and
                receipt.observed_at >= challenge.observed_at and
                receipt.observed_at < challenge.response_end and
                receipt.response_end == nil,
              "PONG is not the matching timely original native proof"
            )

            {identity, challenge, receipt}

          true ->
            await_pair(namespace, sid, host, entered, deadline, pending, count + 1)
        end
    after
      left(deadline) ->
        Files.fail("no actual native CHALLENGE/PONG completed while the foreign handler was held")
    end
  end

  defp identity_json(identity),
    do:
      Map.new(identity, fn {key, value} ->
        {Atom.to_string(key),
         if(key in [:namespace, :id, :incarnation],
           do: Base.encode16(value, case: :lower),
           else: if(is_atom(value), do: Atom.to_string(value), else: value)
         )}
      end)

  defp receipt_json(receipt),
    do:
      Map.new(receipt, fn {key, value} ->
        {Atom.to_string(key),
         if(is_atom(value) and not is_nil(value), do: Atom.to_string(value), else: value)}
      end)

  defp record(path, row), do: File.write!(path, JSON.encode!(row) <> "\n", [:append])

  defp principal_map,
    do: %{
      "kind" => "authenticated",
      "subject" => "foundation-controller",
      "tenant" => nil,
      "delegation_id" => nil
    }

  defp launch_profile(worker, argv, executable) do
    descriptor = Services.descriptor()

    policy = fn request, authority, access ->
      if access.principal == %Principal{kind: :authenticated, subject: "foundation-controller"} and
           access.dispatch.namespace == "app.native-renewal/1" and access.dispatch.name == "hold" do
        {:ok,
         %Admission.Evidence{
           authority: authority,
           deployment_id: descriptor["deployment_sha256"],
           bindings: %{},
           isolation: :external
         },
         %Admission.Grant{
           authority: authority,
           deployment_id: descriptor["deployment_sha256"],
           request: request,
           access: access
         }}
      else
        {:error, Error.new(:admission_denied)}
      end
    end

    %{
      id: worker,
      exe: executable,
      argv: argv,
      env: %{},
      catalog: nil,
      release: descriptor["release_id"],
      digest: descriptor["deployment_sha256"],
      handler:
        Map.drop(descriptor, ~w(release_id deployment_sha256 codec_version guest_protocol)),
      principal: principal_map(),
      access_profile: "constrained_service",
      interaction: :managed,
      channel: :stdio,
      hard_ms: 120_000,
      reserve_ms: 500,
      admission_policy: policy
    }
  end

  defp route(route) do
    names =
      ~w(address port data_address data_port server_name certfile keyfile cacertfile profiles)

    Files.keys!(route, names)
    Map.new(route, fn {key, value} -> {String.to_existing_atom(key), value} end)
  end

  defp installed_python_files(host) do
    Snakepit.Qualification.Packages.verified_cargo_artifacts!(
      host["packages"]["artifacts"],
      host["packages"]["results"]
    )

    artifacts = Files.read_json(host["packages"]["artifacts"])
    [python] = Enum.filter(artifacts["artifacts"]["python"], &(&1["name"] == "snakepit-guest"))
    wheel = python["wheel"]
    original = artifacts["root"]

    check(
      String.starts_with?(wheel["path"], original <> "/"),
      "wheel path escaped its recorded capsule"
    )

    wheel =
      Map.put(
        wheel,
        "path",
        Path.dirname(Path.expand(host["packages"]["artifacts"])) <>
          String.replace_prefix(wheel["path"], original, "")
      )

    Files.verify_artifact!(wheel)
    {:ok, entries} = :zip.extract(String.to_charlist(wheel["path"]), [:memory])

    files =
      for {path, bytes} <- entries,
          name = List.to_string(path),
          String.starts_with?(name, "snakepit_guest/") and String.ends_with?(name, ".py"),
          into: %{},
          do: {name, Files.sha(bytes)}

    check(map_size(files) in 1..32, "installed SDK wheel Python inventory missing")
    files
  end
end
