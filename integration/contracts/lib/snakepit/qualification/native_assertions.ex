defmodule Snakepit.Qualification.NativeAssertions do
  @moduledoc "Exact source-owned native assertions; empty Cargo selections never qualify a cell."
  alias Snakepit.Qualification.Packages.{Files, Command}
  alias Snakepit.Qualification.NativeIdentity
  @root Path.expand("../../../../..", __DIR__)
  @helper Path.join(@root, "integration/contracts/qualification/packages/fixtures/capture_command.py")
  @shared ~w(
    guard_tests::process_owned_permit_checks_pid_before_inherited_lock
    tests::worker_identity_is_measured_in_utf8_bytes
    tests::bad_hello_eof_and_hello_write_close_once
    tests::close_precedes_reply_panic_is_cached_and_never_awaits_trailing_eof
    tests::provisional_cleanup_covers_panic_commit_encode_and_expiry
    tests::abort_panic_preserves_integrity_failure_and_closes_once
    tests::write_failure_after_commit_does_not_abort_a_committed_result
    tests::typed_errors_keep_messages_and_allow_the_next_request
    tests::invalid_payload_and_scope_cannot_reach_foreign_invocation
    tests::duplicate_gap_and_known_attempt_are_distinct_refusals
    tests::grant_origin_duplicate_renewal_and_expiry_are_causal
    deadline_io::tcp_tests::actual_tcp_partial_prefix_has_one_original_end
  )
  @linux ~w(
    deadline_io::posix_tests::partial_native_pipe_does_not_refresh_the_absolute_end
    deadline_io::posix_tests::saturated_native_pipe_retains_files_until_retirement
  )
  @windows ~w(
    deadline_io::win::tests::transport_deadline_startup_retains_owner_until_actual_join
    deadline_io::win::tests::transport_deadline_expired_startup_closes_inputs_without_a_worker
    deadline_io::win::tests::cancellation_accepted_retains_worker_buffer_and_handles_until_completion
    deadline_io::win::tests::cancellation_before_syscall_entry_retains_original_generation
    deadline_io::win::tests::replacement_uses_same_worker_and_clears_inheritance_before_dispatch
  )
  @local ~w(
    actual_local_carrier_histories
    native_local_full_frame_roundtrip native_local_wrong_pid native_local_wrong_proof
    native_local_oversize_before_body native_local_partial_controller native_local_partial_peer
    native_local_stalled_peer native_local_stalled_controller
    native_local_stop_before_bind_retires_listener native_local_stop_before_proof_retires_peer
    native_local_stop_bypasses_blocked_output native_local_prebind_peer_waits_for_exact_pid
  )
  def inventory(target) do
    platform = if String.ends_with?(target, "-pc-windows-msvc"), do: @windows, else: @linux
    [
      {"guest-default", ["-p", "snakepit-guest", "--lib"], @shared ++ platform},
      {"guest-tls", ["-p", "snakepit-guest", "--lib", "--features", "tls"],
        @shared ++ platform ++ ["tls::tests::numeric_route_grammar_refuses_every_hostname_before_socket_creation"]},
      {"local", ["-p", "snakepit-local", "--test", "carrier"], @local}
    ]
  end
  def run(host, output) do
    Files.fresh!(output)
    target = host["target"]
    env = [{"CARGO_NET_OFFLINE", "true"}, {"RUSTC", host["tools"]["rustc"]},
      {"RUSTFLAGS", nil}, {"CARGO_ENCODED_RUSTFLAGS", nil}, {"PYTHONDONTWRITEBYTECODE", "1"}]
    log = Path.join(output, "commands")
    identity = NativeIdentity.run!(host, Path.join(output, "native-runtime"), env)
    compiler = Files.artifact(host["tools"]["rustc"])
    {rustc, rustc_command} = Command.machine!(host["tools"]["rustc"], ["-vV"], @root, env,
      log, host["tools"]["python"], @helper, 30_000)
    :ok = NativeIdentity.validate_rustc!(rustc, target)
    unless rustc_command["executable_sha256"] == compiler["sha256"],
      do: Files.fail("selected rustc executable differs from actual command image")
    run = fn args -> Command.machine!(host["tools"]["cargo"], args, @root, env, log,
      host["tools"]["python"], @helper) end
    results = for {variant, selection, required} <- inventory(target) do
      base = ["test", "--manifest-path", "native/Cargo.toml", "--locked", "--offline", "--target", target] ++ selection
      {listed, list_command} = run.(base ++ ["--", "--list", "--format", "terse"])
      names = listed |> String.split("\n", trim: true) |> Enum.filter(&String.ends_with?(&1, ": test"))
        |> Enum.map(&String.trim_trailing(&1, ": test"))
      unless length(names) == length(Enum.uniq(names)) and Enum.all?(required, &(&1 in names)),
        do: Files.fail("required #{variant} native producer absent or duplicate")
      assertions = for name <- required do
        {actual, command} = run.(base ++ [name, "--", "--exact", "--test-threads", "1", "--nocapture"])
        unless String.contains?(actual, "test " <> name <> " ... ok") and
          String.contains?(actual, "test result: ok. 1 passed; 0 failed; 0 ignored;"),
          do: Files.fail("native assertion did not actually execute exactly once: " <> name)
        %{"id" => name, "state" => "executed_passed", "command" => command}
      end
      %{"variant" => variant, "selection" => selection, "discovery" => list_command, "assertions" => assertions}
    end
    unless compiler == Files.artifact(host["tools"]["rustc"]) and
      identity["python"] == Files.artifact(host["tools"]["python"]),
      do: Files.fail("selected native tool image changed during assertions")
    report = %{"schema" => "snakepit.foundation.native-assertions/1", "state" => "executed_passed",
      "target" => target, "native_runtime" => identity,
      "rustc" => %{"executable" => compiler, "identity" => String.trim(rustc), "command" => rustc_command},
      "lock" => Files.artifact(Path.join(@root, "native/Cargo.lock")),
      "source" => Files.inventory(Path.join(@root, "native/crates")), "results" => results}
    path = Path.join(output, "assertions.json")
    Files.write_json(path, report)
    Files.artifact(path)
  end
end
