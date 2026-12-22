defmodule Snakepit.Sub.Binding do
  @moduledoc "VM-bound guest acquisition through Sub."
  alias SubCore.Channel

  def launch(profile, settings) when settings == %{} do
    profile =
      Map.merge(profile, %{provider: __MODULE__, containment: Channel.containment(), ttl: nil})

    Snakepit.Worker.Stdio.start_link(profile, Channel)
  end

  def launch(_, _), do: {:error, Snakepit.Core.Error.new(:invalid_custody)}
  def bind(handle), do: Channel.bind(handle, Sub)

  def start(%{exe: exe, argv: argv, session: id, containment: scope} = profile, at) do
    Sub.spawn_async(exe, argv,
      session_id: id,
      owner: self(),
      owner_death: :terminate,
      containment: scope,
      env_mode: :replace,
      env: Channel.environment(profile),
      stdin: :pipe,
      stdout: :capture,
      stderr: :capture,
      output: %{bytes: 524_288, overflow: :block, retention_ms: 10_000},
      deadline: at
    )
  end
end
