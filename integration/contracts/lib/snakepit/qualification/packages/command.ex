defmodule Snakepit.Qualification.Packages.Command do
  @moduledoc false
  alias Snakepit.Qualification.Packages.Files, as: F
  alias Snakepit.Qualification.Packages.CommandLane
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

  def run!(program,args,cwd,env,logroot,timeout_ms \\ 1_800_000, opts \\ []) do
    started=System.monotonic_time(:millisecond)
    unless is_integer(timeout_ms) and timeout_ms in 1..7_210_000,
      do: F.fail("invalid original command deadline")
    if Process.get({__MODULE__, :unresolved}),
      do: F.fail("this command owner retains an unresolved acquisition/process; no further tool admission")
    validate_arguments!(args, env)
    executable = System.find_executable(program) || F.fail("required tool unavailable: #{program}")
    {launcher, launched_args} = launcher(executable, args)
    id=System.unique_integer([:positive,:monotonic]) |> Integer.to_string()
    deadline = min(started + timeout_ms, Keyword.get(opts, :deadline, started + timeout_ms))
    :ok = CommandLane.ensure_admission!(deadline)
    options=[:binary,:exit_status,:eof,:use_stdio,:stderr_to_stdout,:hide,
      {:args,Enum.map(launched_args,&String.to_charlist/1)}, {:cd,String.to_charlist(cwd)},
      {:env,Enum.map(env,fn {k,v}->{String.to_charlist(k),if(v==nil,do: false,else: String.to_charlist(v))} end)}]
    File.mkdir_p!(logroot)
    base=%{"program"=>executable,"launcher"=>launcher,"args"=>args,"cwd"=>cwd,"environment"=>Map.new(env, fn {key,value} -> {key,if(is_nil(value),do: nil,else: F.sha(value))} end),
      "creator_pid"=>System.pid(),"original_deadline_ms"=>deadline,"command_id"=>id,
      "executable_sha256"=>executable_pin!(executable),"launcher_sha256"=>executable_pin!(launcher)}
    command_record!(Path.join(logroot,id<>".intent.json"), Map.merge(base,%{"state"=>"acquisition_pending","root_exit_observed"=>false}))
    lease = CommandLane.reserve!(:command, %{command_id: id, audit: logroot, executable: executable}, deadline)
    parent=self(); ref=make_ref()
    {owner, monitor}=spawn_monitor(fn ->
      Process.flag(:trap_exit,true)
      :ok = CommandLane.register!(lease)
      Process.put({__MODULE__, :lease}, lease)
      caller=Process.monitor(parent)
      {state,code,out,pid,eof}=owned(launcher,options,deadline,parent,ref,caller,base,logroot)
      same = executable_pin!(executable) == base["executable_sha256"] and executable_pin!(launcher) == base["launcher_sha256"]
      state = if same, do: state, else: "executable_changed"
      File.write!(Path.join(logroot,id<>".log"),out,[:exclusive,:sync])
      receipt=Map.merge(base,%{"os_pid"=>pid,"state"=>state,"exit"=>code,"output_sha256"=>F.sha(out),
        "output_path"=>Path.join(logroot,id<>".log"),"output_bytes"=>byte_size(out),
        "elapsed_ms"=>System.monotonic_time(:millisecond)-started,"root_exit_observed"=>is_integer(code),
        "output_complete"=>eof,"descendant_cessation"=>"not_asserted",
        "cleanup"=>if(is_integer(code),do: "process_exit_observed",else: "unresolved_process; retain original resources")})
      check = Keyword.get(opts, :retirement_check, fn _ -> :ok end)
      true = is_function(check, 1)
      retired = is_integer(code) and eof and check.(receipt) == :ok
      receipt = Map.put(receipt, "native_retirement_verified", retired)
      command_record!(Path.join(logroot,id<>".json"),receipt)
      CommandLane.completed(lease, retired, Map.take(receipt,
        ~w(command_id os_pid root_exit_observed output_complete exit native_retirement_verified)))
      Process.demonitor(caller,[:flush])
      send(parent,{ref,:result,{out,receipt}})
    end)
    {out,receipt}=await(owner,monitor,ref,deadline,base,logroot,nil,nil)
    if receipt["root_exit_observed"] and receipt["output_complete"] and receipt["owner_down_observed"] and
        receipt["native_retirement_verified"] do
      :ok = CommandLane.join!(lease, deadline)
    else
      CommandLane.fence(lease, "logical_or_native_completion_unresolved")
    end
    unless receipt["state"]=="exited" and receipt["exit"]==0 and receipt["root_exit_observed"] and
      receipt["output_complete"] and receipt["owner_down_observed"] and receipt["native_retirement_verified"],
      do: F.fail("package command failed; see receipt #{id}")
    {out,receipt}
  end

  defp owned(launcher,options,deadline,parent,ref,caller,base,logs) do
    if System.monotonic_time(:millisecond) >= deadline or not Process.alive?(parent) do
      {"expired_or_caller_down_before_acquisition",nil,<<>>,nil,false}
    else
      acquire(launcher,options,deadline,parent,ref,caller,base,logs)
    end
  end
  defp acquire(launcher,options,deadline,parent,ref,caller,base,logs) do
    platform=if match?({:win32,_},:os.type()),do: [:overlapped_io],else: []
    case open(launcher,platform++options) do
      {:ok,port} ->
        pid=case Port.info(port,:os_pid) do {:os_pid,pid}->pid; _->nil end
        CommandLane.acquired(Process.get({__MODULE__, :lease}), pid)
        send(parent,{ref,:acquired,pid})
        try do
          # Keep the acquired process identity even if later output or final
          # receipt I/O fails. An intent alone cannot name an acquired child.
          command_record!(Path.join(logs,base["command_id"]<>".acquired.json"),
            Map.merge(base,%{"state"=>"acquired","os_pid"=>pid,"root_exit_observed"=>false}))
          {state,code,out,eof}=collect(port,deadline,[],0,nil,false,caller,ref)
          {state,code,out,pid,eof}
        after
          close(port)
        end
      :failed -> {"acquisition_failed",nil,<<>>,nil,false}
    end
  end
  defp open(launcher,options) do
    {:ok,Port.open({:spawn_executable,String.to_charlist(launcher)},options)}
  rescue
    _ -> :failed
  end

  defp await(owner,monitor,ref,deadline,base,logs,pid,result) do
    if System.monotonic_time(:millisecond) >= deadline do
      send(owner,{ref,:cancel})
      pending(base,logs,pid,"deadline",false)
    else
      await_observation(owner,monitor,ref,deadline,base,logs,pid,result)
    end
  end
  defp await_observation(owner,monitor,ref,deadline,base,logs,pid,result) do
    receive do
      {^ref,:acquired,observed} -> await(owner,monitor,ref,deadline,base,logs,observed,result)
      {^ref,:result,completed} -> await(owner,monitor,ref,deadline,base,logs,pid,completed)
      {:DOWN,^monitor,:process,^owner,:normal} when not is_nil(result) ->
        if System.monotonic_time(:millisecond) >= deadline do
          pending(base,logs,pid,"deadline",true)
        else
          {output,record}=result
          unless record["root_exit_observed"],do: Process.put({__MODULE__,:unresolved},base["command_id"])
          retired=Map.put(record,"owner_down_observed",true)
          command_record!(Path.join(logs,base["command_id"]<>".owner-down.json"),retired)
          {output,retired}
        end
      {:DOWN,^monitor,:process,^owner,_} -> pending(base,logs,pid,"owner_failed",true)
    after max(deadline-System.monotonic_time(:millisecond),0) ->
      send(owner,{ref,:cancel})
      pending(base,logs,pid,"deadline",false)
    end
  end
  defp pending(base,logs,pid,state,down) do
    Process.put({__MODULE__,:unresolved},base["command_id"])
    record=Map.merge(base,%{"state"=>state,"exit"=>nil,"os_pid"=>pid,
      "root_exit_observed"=>false,"output_complete"=>false,"owner_down_observed"=>down,
      "cleanup"=>"unresolved_process; retain original resources","descendant_cessation"=>"not_asserted"})
    command_record!(Path.join(logs,base["command_id"]<>".pending.json"),record)
    {<<>>,record}
  end
  defp command_record!(path,record),do: File.write!(path,JSON.encode!(record)<>"\n",[:exclusive,:sync])

  defp executable_pin!(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} -> F.sha(F.read(path))
      _ -> F.fail("tool identity requires the actual installed executable/script path, not a symlink or missing path: #{path}")
    end
  end

  defp validate_arguments!(args,env) do
    unless is_list(args) and length(args) <= 128 and
      Enum.all?(args,&(is_binary(&1) and byte_size(&1) <= 8192 and not String.contains?(&1,<<0>>))) and
      Enum.sum(Enum.map(args,&byte_size/1)) <= 1_048_576 and
      is_list(env) and length(env) <= 128 and Enum.all?(env,fn
        {key,value} when is_binary(key) and (is_binary(value) or is_nil(value)) ->
          byte_size(key) in 1..128 and not String.contains?(key,[<<0>>,"="]) and
          (is_nil(value) or (byte_size(value) <= 8192 and not String.contains?(value,<<0>>)))
        _ -> false
      end),do: F.fail("command arguments/environment exceed the finite input bounds")
  end

  # Cargo's stdout is a machine channel; warnings on stderr must neither corrupt
  # JSON/path lists nor disappear from evidence. The helper has two bounded drains
  # and a real root-exit receipt. The ordinary merged logger remains appropriate
  # for human compiler/build diagnostics.
  def machine!(program, args, cwd, env, logroot, python, helper, timeout_ms \\ 1_800_000) do
    started = System.monotonic_time(:millisecond)
    unless is_integer(timeout_ms) and timeout_ms in 1..1_800_000,
      do: F.fail("invalid original machine command deadline")
    ending = started + timeout_ms
    :ok = CommandLane.ensure_admission!(ending)
    if Process.get({__MODULE__, :unresolved}),
      do: F.fail("this command owner retains an unresolved acquisition/process; no further tool admission")
    validate_arguments!(args, env)
    executable = System.find_executable(program) || F.fail("required tool unavailable: #{program}")
    {launcher, launched_args} = launcher(executable, args)
    id = "machine-" <> Integer.to_string(System.unique_integer([:positive, :monotonic]))
    File.mkdir_p!(logroot)
    path = fn suffix -> Path.join(logroot, id <> suffix) end
    input = %{"schema" => "snake.packages.command/1", "executable" => launcher,
      "args" => launched_args, "cwd" => cwd, "environment" => Map.new(env),
      "timeout_ms" => timeout_ms, "limit" => @max_output, "stdout" => path.(".stdout"),
      "stderr" => path.(".stderr"), "receipt" => path.(".result.json")}
    encoded = JSON.encode!(input)
    if byte_size(encoded) > 65_536, do: F.fail("machine command input exceeds helper bound")
    File.write!(path.(".input.json"), encoded, [:exclusive, :sync])
    helper_hash = F.sha(F.read(helper))
    retirement_key = {__MODULE__, :machine_child_retired}
    Process.put(retirement_key, false)
    try do
      {_output, outer} = run!(python, ["-I", "-B", helper, path.(".input.json")], cwd, [], logroot, timeout_ms,
        deadline: ending, retirement_check: fn outer ->
          child = path.(".result.json") |> F.read(65_536) |> F.json()
          true = Enum.sort(Map.keys(child)) == ~w(acquisition_intent attempt channels descendant_cessation elapsed_ms executable_sha256 exit failure input_sha256 original_timeout_ms os_pid owner_pid root_exit_observed schema state)
          true = child["schema"] == "snake.packages.command-result/1" and child["input_sha256"] == F.sha(encoded)
          true = F.read(path.(".input.json"), 65_536) == encoded and helper_hash == F.sha(F.read(helper))
          true = child["owner_pid"] == outer["os_pid"] and child["root_exit_observed"] == true
          true = is_integer(child["exit"]) and is_integer(child["os_pid"]) and child["os_pid"] > 0
          true = child["acquisition_intent"] == path.(".result.json.acquisition-intent.json")
          true = child["original_timeout_ms"] == timeout_ms
          :ok
        end)
      result = F.read_json(path.(".result.json"))
      unless result["schema"] == "snake.packages.command-result/1" and
        result["input_sha256"] == F.sha(F.read(path.(".input.json"))) and
        helper_hash == F.sha(F.read(helper)), do: F.fail("machine command identity changed")
      if result["root_exit_observed"] == true and is_integer(result["exit"]),
        do: Process.put(retirement_key, true)
      unless result["state"] == "exited" and result["exit"] == 0 and result["root_exit_observed"] == true,
        do: F.fail("machine package command failed; see #{id}.result.json")
      for channel <- ~w(stdout stderr) do
        bytes = F.read(path.("." <> channel), @max_output)
        pin = result["channels"][channel]
        unless is_integer(pin["bytes"]) and pin["bytes"] in 0..@max_output and
          pin["path"] == path.("." <> channel) and pin["bytes"] == byte_size(bytes) and
          pin["sha256"] == F.sha(bytes), do: F.fail("machine output commitment mismatch")
      end
      {F.read(path.(".stdout"), @max_output), Map.merge(result, %{"helper_sha256" => helper_hash, "helper_command" => outer})}
    catch
      kind, reason ->
        # The Python helper's exit only retires that helper. Failed/absent
        # original child evidence retains a separate machine-command charge.
        unless Process.get(retirement_key) do
          Process.put({__MODULE__, :unresolved}, %{machine: id,
            helper_debt: Process.get({__MODULE__, :unresolved}), input: path.(".input.json")})
        end
        :erlang.raise(kind, reason, __STACKTRACE__)
    after
      Process.delete(retirement_key)
    end
  end
  defp collect(_port,ends,acc,_size,code,true,_caller,_ref) when is_integer(code) do
    state=if System.monotonic_time(:millisecond)<ends,do: "exited",else: "deadline"
    {state,code,acc|>Enum.reverse()|>IO.iodata_to_binary(),true}
  end
  defp collect(port,ends,acc,size,code,eof,caller,ref) do
    remaining=ends-System.monotonic_time(:millisecond)
    if remaining<=0 do
      {"deadline",code,acc|>Enum.reverse()|>IO.iodata_to_binary(),eof}
    else
    receive do
      {^port,{:data,bytes}} ->
        if size+byte_size(bytes)>@max_output do
          {"output_limit",code,acc|>Enum.reverse()|>IO.iodata_to_binary(),eof}
        else
          collect(port,ends,[bytes|acc],size+byte_size(bytes),code,eof,caller,ref)
        end
      {^port,{:exit_status,status}} -> collect(port,ends,acc,size,status,eof,caller,ref)
      {^port,:eof} -> collect(port,ends,acc,size,code,true,caller,ref)
      {:EXIT,^port,:normal} -> collect(port,ends,acc,size,code,eof,caller,ref)
      {:EXIT,^port,_} -> {"port_failed",code,acc|>Enum.reverse()|>IO.iodata_to_binary(),eof}
      {:DOWN,^caller,:process,_,_} -> {"caller_down",code,acc|>Enum.reverse()|>IO.iodata_to_binary(),eof}
      {^ref,:cancel} -> {"deadline",code,acc|>Enum.reverse()|>IO.iodata_to_binary(),eof}
    after remaining ->
      {"deadline",code,acc|>Enum.reverse()|>IO.iodata_to_binary(),eof}
    end
    end
  end
  defp close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end
end
