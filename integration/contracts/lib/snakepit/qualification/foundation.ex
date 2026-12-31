defmodule Snakepit.Qualification.Foundation do
  @moduledoc "Finite source-owned semantic coordinator. Absence never supplies a positive witness."
  alias Snakepit.Qualification.Packages.{Files, NativeScope}
  @root Path.expand("../../../../..", __DIR__)
  @project Path.join(@root, "integration/contracts")
  @targets ~w(x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu x86_64-pc-windows-msvc aarch64-pc-windows-msvc)
  @cases [
    {"Q-10", "admission", ~w(Q10.admission.neutral Q10.admission.endpoint Q10.admission.authority Q10.admission.provider Q10.property.P1 Q10.property.P2 Q10.property.stale_context), ~w(mix python)},
    {"Q-11", "identity", ~w(Q11.identity.fence Q11.identity.sequence Q11.identity.commitment), ~w(mix python cargo rustc openssl)},
    {"Q-12", "settlement", ~w(Q12.settlement.effect_loss Q12.settlement.late_metadata Q12.settlement.invalid_terminal), ~w(mix python)},
    {"Q-13", "deadline", ~w(Q13.deadline.original Q13.deadline.caller Q13.deadline.transport), ~w(mix python cargo rustc openssl)},
    {"Q-14", "cleanup", ~w(Q14.cleanup.truth Q14.cleanup.primary Q14.cleanup.no_release), ~w(mix python cargo rustc openssl)},
    {"Q-15", "pool", ~w(Q15.debt.original Q15.debt.third_domain Q15.debt.independent Q15.debt.reclamation_authority Q15.debt.exact_release Q15.debt.blocked_verifier Q15.effects.preparation Q15.effects.diagnostic Q15.effects.close Q15.effects.startup Q15.effects.reconnect Q15.effects.runtime_reconciliation Q15.effects.lifecycle_startup Q15.effects.lifecycle_shutdown Q15.effects.lifecycle_authority Q15.effects.pool_subscription Q15.effects.pool_subscription_retirement Q15.effects.pool_invalid_peer Q15.effects.startup_validation Q15.effects.runtime_topology_restart Q15.effects.runtime_root_restart Q15.effects.runtime_cross_lane Q15.effects.lifecycle_root_authority Q15.effects.endpoint_generation_retirement Q15.effects.endpoint_generation_disposal Q15.effects.runtime_connection_generation), ~w(mix python)},
    {"Q-16", "codec", ~w(Q16.codec.corpus Q16.codec.aggregate Q16.codec.coalesced), ~w(mix python cargo rustc openssl)},
    {"Q-17", "tls", ~w(Q17.transport.mtls Q17.transport.identity Q17.transport.deadline Q17.transport.local Q17.rust.mtls_buffered Q17.rust.identity_alpn_chain Q17.rust.candidate_capacity Q17.rust.partial_write_deadline Q17.rust.preexpired Q17.rust.stale_sibling Q17.rust.role_before_acquisition Q17.otp.prebind Q17.otp.alpn_version_certificate Q17.otp.handshake_deadline Q17.local.cancellation_cuts Q17.local.independent_sibling Q17.local.frame_bounds Q17.otp.frame_admission), ~w(mix python cargo rustc openssl)},
    {"Q-18", "recovery", ~w(Q18.recovery.fixed Q18.recovery.no_adoption Q18.recovery.process), ~w(mix python cargo rustc openssl)},
    {"Q-19", "renewal", ~w(Q19.renewal.original Q19.renewal.serial Q19.renewal.separate_native Q19.native.python Q19.native.rust), ~w(mix python cargo rustc openssl)},
    {"Q-20", "external", ~w(Q20.external.python Q20.external.rust Q20.external.no_kill Q20.external.one_shot), ~w(mix python cargo rustc openssl)}
  ]
  def registry do
    Enum.map(@cases, fn {id, name, witnesses, tools} ->
      directory = if id in ["Q-17", "Q-20"], do: "fixtures/foundation/tests", else: "test"
      %{"case_id" => id, "source" => directory <> "/foundation_" <> name <> "_test.exs",
        "witnesses" => witnesses, "tools" => tools}
    end)
  end

  def validate_host!(host) do
    Files.keys!(host, ~w(schema target seed tools packages fixture_inputs repository))
    unless host["schema"] == "snakepit.foundation.host/1" and host["target"] in @targets and
      is_integer(host["seed"]) and host["seed"] in 0..4_294_967_295,
      do: Files.fail("invalid foundation host identity, target or reproducible seed")
    Files.keys!(host["tools"], ~w(mix python cargo rustc openssl))
    for {_, path} <- host["tools"], path != nil do
      unless is_binary(path) and Path.type(path) == :absolute, do: Files.fail("tools must use absolute explicit paths")
    end
    unless is_nil(host["packages"]) or (is_map(host["packages"]) and
      Enum.sort(Map.keys(host["packages"])) == ~w(artifacts results)), do: Files.fail("invalid package evidence input")
    unless is_nil(host["fixture_inputs"]) or (is_binary(host["fixture_inputs"]) and
      Path.type(host["fixture_inputs"]) == :absolute), do: Files.fail("fixture inputs must be an explicit file")
    Files.keys!(host["repository"], ~w(root head source_manifest source_sha256))
    unless Path.expand(host["repository"]["root"]) == @root, do: Files.fail("host source root differs from the actual owner project")
    Snakepit.Qualification.Source.verify!("snakepit", host["repository"])
    host
  end

  def run(selection, manifest, output) do
    selected = if selection == "all-pit", do: registry(), else: Enum.filter(registry(), &(&1["case_id"] == selection))
    if selected == [], do: Files.fail("unknown case selector")
    host = manifest |> Files.read_json() |> validate_host!()
    if Path.expand(output) == @root or String.starts_with?(Path.expand(output), @root <> "/"),
      do: Files.fail("qualification output must be outside governed source")
    Files.fresh!(output)
    source_evidence = Snakepit.Qualification.Source.verify!("snakepit", host["repository"])
    source = Files.read_json(host["repository"]["source_manifest"]["path"])["target"]
    identity = source_evidence["source_sha256"]
    input_sha = Files.sha(Files.read(manifest))
    Files.write_json(Path.join(output, "source-inputs.json"), source)
    {results, _} = Enum.map_reduce(selected, nil, fn case_, stopped ->
      if stopped do
        {%{"case_id" => case_["case_id"], "witnesses" => case_["witnesses"],
          "commands" => [], "assertion_reports" => [], "target" => host["target"],
          "state" => "executed_failed", "execution" => "not_started",
          "reason" => "Runner stopped after #{stopped}; retain original resource/audit evidence before any successor VM"}, stopped}
      else
        result = run_case(case_, host, manifest, output)
        {result, if(result["state"] == "executed_failed", do: case_["case_id"], else: nil)}
      end
    end)
    ^source_evidence = Snakepit.Qualification.Source.verify!("snakepit", host["repository"])
    state = cond do
      Enum.all?(results, &(&1["state"] == "executed_passed")) -> "executed_passed"
      Enum.any?(results, &(&1["state"] == "executed_failed")) -> "executed_failed"
      true -> "awaiting_host"
    end
    report = %{"schema" => "snakepit.foundation.results/1", "selection" => selection,
      "target" => host["target"], "seed" => host["seed"], "state" => state,
      "qualified" => state == "executed_passed", "source_identity" => identity,
      "source_evidence" => source_evidence, "source_manifest" => host["repository"]["source_manifest"],
      "host_manifest_sha256" => input_sha, "results" => results,
      "scope" => "Only listed assertions, actual target and command receipts; no implicit cross-target qualification"}
    Files.write_json(Path.join(output, "results.json"), report)
    report
  end

  defp run_case(case_, host, manifest, output) do
    root = Path.join(output, case_["case_id"])
    File.mkdir!(root)
    base = %{"case_id" => case_["case_id"], "witnesses" => case_["witnesses"],
      "commands" => [], "assertion_reports" => [], "target" => host["target"]}
    missing = Enum.filter(case_["tools"], fn name ->
      path = host["tools"][name]
      is_nil(path) or not File.regular?(path)
    end)
    cond do
      case_["case_id"] == "Q-19" and not File.regular?(Path.join(@project, "lib/snakepit/qualification/native_renewal.ex")) ->
        Map.merge(base, %{"state" => "executed_failed", "reason" => "required protected-native renewal fixture source absent; pure reducer witnesses do not close Q-19"})
      not File.regular?(Path.join(@project, case_["source"])) ->
        Map.merge(base, %{"state" => "executed_failed", "reason" => "required source fixture absent"})
      missing != [] -> Map.merge(base, %{"state" => "awaiting_host", "reason" => "missing actual tools", "missing" => missing})
      case_["case_id"] in ~w(Q-16 Q-17 Q-19 Q-20) and (is_nil(host["packages"]) or is_nil(host["fixture_inputs"])) ->
        Map.merge(base, %{"state" => "awaiting_host", "reason" => "verified extracted SDKs and explicit native/service fixture inputs required"})
      true -> execute_case(case_, host, manifest, root, base)
    end
  end

  defp execute_case(case_, host, manifest, root, base) do
    logs = Path.join(root, "commands")
    assertion_path = Path.join(root, "assertions.json")
    env = [{"MIX_ENV", "test"}, {"SNAKEPIT_FOUNDATION_HOST", Path.expand(manifest)},
      {"SNAKEPIT_FOUNDATION_CASE", case_["case_id"]}, {"SNAKEPIT_FOUNDATION_REPORT", assertion_path},
      {"SNAKEPIT_FOUNDATION_OUTPUT", root}, {"PYTHONDONTWRITEBYTECODE", "1"}]
    env = if case_["case_id"] == "Q-19", do: [{"SNAKEPIT_NATIVE_QUALIFICATION", "1"},
      {"MIX_BUILD_PATH", Path.join(root, "native-build")}, {"HEX_OFFLINE", "1"} | env],
      else: [{"SNAKEPIT_NATIVE_QUALIFICATION", nil} | env]
    env = if case_["case_id"] == "Q-15", do: [{"SNAKEPIT_RUNTIME_QUALIFICATION", "1"},
      {"MIX_BUILD_PATH", Path.join(root, "runtime-build")}, {"HEX_OFFLINE", "1"} | env],
      else: [{"SNAKEPIT_RUNTIME_QUALIFICATION", nil} | env]
    try do
      versions = versions!(host, case_["tools"], root, logs, env)
      if case_["case_id"] in ~w(Q-16 Q-17 Q-19 Q-20) do
        Snakepit.Qualification.Packages.verified_cargo_artifacts!(host["packages"]["artifacts"], host["packages"]["results"])
      end
      sources = if case_["case_id"] == "Q-10", do: [case_["source"], "test/direct_test.exs"], else: [case_["source"]]
      args = ["test"] ++ sources ++ ["--seed", Integer.to_string(host["seed"]), "--max-failures", "1"]
      {_, command} = native_command!(host, host["tools"]["mix"], args, @project, env, logs)
      assertions = Files.read_json(assertion_path)
      validate_assertions!(assertions, case_["witnesses"])
      unless assertions["seed"] == host["seed"], do: Files.fail("actual generated-history seed differs")
      extra = language_checks(case_["case_id"], host, root, logs, env)
      Map.merge(base, %{"state" => "executed_passed", "commands" => [command | extra],
        "assertion_reports" => [Files.artifact(assertion_path)], "tool_observations" => versions})
    rescue
      e -> Map.merge(base, %{"state" => "executed_failed", "reason" => Exception.message(e),
        "command_receipts" => if(File.dir?(logs), do: Files.inventory(logs), else: [])})
    end
  end

  def validate_assertions!(report, witnesses) do
    Files.keys!(report, ~w(schema tests failures skipped witnesses case_ids properties seed resource_ownership))
    unless report["schema"] == "snakepit.foundation.assertions/1" and report["tests"] > 0 and
      report["failures"] == 0 and report["skipped"] == 0 and is_integer(report["seed"]) and
      is_list(report["case_ids"]) and length(report["case_ids"]) == report["tests"] and
      length(Enum.uniq(report["case_ids"])) == report["tests"] and
      Enum.sort(report["witnesses"]) == Enum.sort(witnesses),
      do: Files.fail("required positive assertions were absent, skipped, duplicated or failed")
    owner = report["resource_ownership"]
    Files.keys!(owner, ~w(state capacity charged records))
    unless owner["state"] == "clear" and owner["capacity"] == 4 and owner["charged"] == 0 and owner["records"] == [],
      do: Files.fail("original service owners remain live or unresolved; stop the runner and retain original audit/configuration")
    expected = if "Q10.property.P1" in witnesses,
      do: [%{"family" => "Pit.P1", "max_runs" => 100, "history_min" => 1, "history_max" => 20},
        %{"family" => "Pit.P2", "max_runs" => 20, "contenders_min" => 1, "contenders_max" => 4}], else: []
    unless Enum.sort(report["properties"]) == Enum.sort(expected), do: Files.fail("generated property budget or actual passing inventory differs")
    :ok
  end

  defp versions!(host, tools, cwd, logs, env) do
    unless System.version() == "1.20.5" and List.to_string(:erlang.system_info(:otp_release)) == "29",
      do: Files.fail("qualification requires Elixir1.20.5 and OTP29.1.2")
    otp_file = Path.join([List.to_string(:code.root_dir()), "releases", "29", "OTP_VERSION"])
    unless String.trim(Files.read(otp_file)) == "29.1.2", do: Files.fail("OTP patch identity differs")
    machine = Snakepit.Qualification.NativeTarget.observation!(cwd, logs, env, host["tools"]["python"])
    unless Snakepit.Qualification.NativeTarget.classify!(machine) == host["target"],
      do: Files.fail("actual native process/kernel target differs or is emulated")
    Files.write_json(Path.join(cwd, "native-machine.json"), machine)
    Enum.map(tools, fn name ->
      args = if name == "openssl", do: ["version"], else: ["--version"]
      {value, command} = native_command!(host, host["tools"][name], args, cwd, env, logs, 30_000)
      actual = String.trim(value)
      valid = case name do
        "python" -> Regex.match?(~r/\APython 3\.(?:1[3-9]|[2-9][0-9])\./, actual)
        "cargo" -> String.starts_with?(actual, "cargo 1.98.0 ")
        "rustc" -> String.starts_with?(actual, "rustc 1.98.0 ")
        "mix" -> String.contains?(actual, "Mix 1.20.5")
        "openssl" -> String.starts_with?(actual, "OpenSSL ")
      end
      unless valid, do: Files.fail("unapproved actual #{name} tool identity")
      %{"tool" => name, "identity" => actual, "command" => command}
    end)
  end

  defp language_checks(id, host, root, logs, env) do
    python = if id in ~w(Q-11 Q-13 Q-14 Q-16 Q-18) do
      report = Path.join(root, "python-sdk.json")
      {_, receipt} = native_command!(host, host["tools"]["python"],
        ["-B", "tools/qualify_python_sdk.py", "--output", report, "--target", host["target"], "--openssl", host["tools"]["openssl"]], @root, env, logs)
      data = Files.read_json(report)
      unless data["state"] == "executed_passed" and data["skipped"] == 0 and
        data["tests"] == data["expected_tests"] and data["tests"] > 0,
        do: Files.fail("Python SDK required assertions missing")
      [%{"kind" => "python-sdk", "command" => receipt, "assertions" => Files.artifact(report)}]
    else [] end
    rust = if id in ~w(Q-11 Q-13 Q-14 Q-16 Q-18) do
      {_, receipt} = native_command!(host, host["tools"]["cargo"],
        ["test", "--manifest-path", "native/Cargo.toml", "--locked", "--offline", "--workspace", "--all-targets"], @root, env, logs)
      [receipt]
    else [] end
    codec = if id == "Q-16" do
      artifact = Snakepit.Qualification.Codecs.run(host, Path.join(root, "codecs"))
      [%{"kind" => "three-language-codecs", "assertions" => artifact}]
    else [] end
    python ++ rust ++ codec
  end
  defp native_command!(host, program, args, cwd, env, logs, timeout_ms \\ 1_800_000) do
    helper = Path.join(@project, "qualification/packages/fixtures/native_scope.py")
    NativeScope.run!(program, args, cwd, env, logs, host["tools"]["python"], helper, timeout_ms)
  end

end
