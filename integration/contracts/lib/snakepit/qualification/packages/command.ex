defmodule Snakepit.Qualification.Packages.Command do
  @moduledoc false
  alias Snakepit.Qualification.Packages.Files, as: F
  @max_output 8_388_608
  def launcher(executable, args, platform \\ :os.type()) do
    if match?({:win32, _}, platform) and String.downcase(Path.extname(executable)) in [".bat", ".cmd"] do
      # Mix is distributed as a command script on native Windows. All variable
      # data goes in pinned files; command-script arguments are finite file paths
      # and flags, never an interpolated language program or shell metacharacter.
      for argument <- [executable | args] do
        if String.contains?(argument, ["\"", "%", "!", "^", "&", "|", "<", ">", "\r", "\n"]),
          do: F.fail("Windows command-script argument needs a metacharacter-free path or file input")
      end
      command = "\"" <> Enum.map_join([executable | args], " ", &("\"" <> &1 <> "\"")) <> "\""
      shell = System.find_executable("cmd.exe") || F.fail("native Windows command processor unavailable")
      {shell, ["/D", "/S", "/C", command]}
    else
      {executable, args}
    end
  end

  def run!(program,args,cwd,env,logroot,timeout_ms \\ 1_800_000) do
    executable = System.find_executable(program) || F.fail("required tool unavailable: #{program}")
    {launcher, launched_args} = launcher(executable, args)
    id=System.unique_integer([:positive,:monotonic]) |> Integer.to_string()
    started=System.monotonic_time(:millisecond)
    options=[:binary,:exit_status,:use_stdio,:stderr_to_stdout,:hide,
      {:args,Enum.map(launched_args,&String.to_charlist/1)}, {:cd,String.to_charlist(cwd)},
      {:env,Enum.map(env,fn {k,v}->{String.to_charlist(k),if(v==nil,do: false,else: String.to_charlist(v))} end)}]
    port=Port.open({:spawn_executable,String.to_charlist(launcher)},options)
    {:os_pid,pid}=Port.info(port,:os_pid)
    {state,code,out}=collect(port,started+timeout_ms,[],0)
    File.mkdir_p!(logroot)
    File.write!(Path.join(logroot,id<>".log"),out)
    receipt=%{"program"=>executable,"launcher"=>launcher,"args"=>args,"cwd"=>cwd,"environment"=>Map.new(env),"os_pid"=>pid,
      "state"=>state,"exit"=>code,"output_sha256"=>F.sha(out),"elapsed_ms"=>System.monotonic_time(:millisecond)-started,
      "cleanup"=>if(state=="exited",do: "process_exit_observed",else: "unresolved_process; retain original resources")}
    F.write_json(Path.join(logroot,id<>".json"),receipt)
    unless state=="exited" and code==0,do: F.fail("package command failed; see receipt #{id}")
    {out,receipt}
  end

  # Cargo's stdout is a machine channel; warnings on stderr must neither corrupt
  # JSON/path lists nor disappear from evidence. The helper has two bounded drains
  # and separate actual root-exit/pipe-transport closure receipts. The ordinary merged logger remains appropriate
  # for human compiler/build diagnostics.
  def machine!(program, args, cwd, env, logroot, python, helper, timeout_ms \\ 1_800_000) do
    executable = System.find_executable(program) || F.fail("required tool unavailable: #{program}")
    {launcher, launched_args} = launcher(executable, args)
    id = "machine-" <> Integer.to_string(System.unique_integer([:positive, :monotonic]))
    File.mkdir_p!(logroot)
    path = fn suffix -> Path.join(logroot, id <> suffix) end
    input = %{"schema" => "snake.packages.command/1", "executable" => launcher,
      "args" => launched_args, "cwd" => cwd, "environment" => Map.new(env),
      "timeout_ms" => timeout_ms, "limit" => @max_output, "stdout" => path.(".stdout"),
      "stderr" => path.(".stderr"), "receipt" => path.(".result.json")}
    F.write_json(path.(".input.json"), input)
    helper_hash = F.sha(F.read(helper))
    {_output, outer} = run!(python, ["-I", helper, path.(".input.json")], cwd, [], logroot, timeout_ms + 10_000)
    result = F.read_json(path.(".result.json"))
    unless result["schema"] == "snake.packages.command-result/1" and
      result["input_sha256"] == F.sha(F.read(path.(".input.json"))) and
      helper_hash == F.sha(F.read(helper)), do: F.fail("machine command identity changed")
    unless result["state"] == "exited" and result["exit"] == 0 and result["root_exit_observed"] == true and
      result["pipe_transports_closed"] == true,
      do: F.fail("machine package command failed; see #{id}.result.json")
    for channel <- ~w(stdout stderr) do
      bytes = F.read(path.("." <> channel))
      pin = result["channels"][channel]
      unless pin["path"] == path.("." <> channel) and pin["bytes"] == byte_size(bytes) and
        pin["sha256"] == F.sha(bytes), do: F.fail("machine output commitment mismatch")
    end
    {F.read(path.(".stdout")), Map.merge(result, %{"helper_sha256" => helper_hash, "helper_command" => outer})}
  end
  defp collect(port,ends,acc,size) do
    remaining=max(ends-System.monotonic_time(:millisecond),0)
    receive do
      {^port,{:data,bytes}} ->
        if size+byte_size(bytes)>@max_output do
          Port.close(port); {"output_limit",nil,acc|>Enum.reverse()|>IO.iodata_to_binary()}
        else
          collect(port,ends,[bytes|acc],size+byte_size(bytes))
        end
      {^port,{:exit_status,code}} -> {"exited",code,acc|>Enum.reverse()|>IO.iodata_to_binary()}
    after remaining ->
      Port.close(port); {"deadline",nil,acc|>Enum.reverse()|>IO.iodata_to_binary()}
    end
  end
end
