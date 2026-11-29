defmodule Snakepit.Local do
  @moduledoc "Explicit local development store configuration. Never chooses a weaker provider."
  def dev_store(opts) when is_list(opts) do
    with Snakepit.Worker.Systemd <- Keyword.get(opts, :provider),
         {:unix, :linux} <- :os.type(),
         true <- is_binary(System.find_executable("systemd-run")) and is_binary(System.find_executable("systemctl")),
         true <- File.regular?("/sys/fs/cgroup/cgroup.controllers"),
         id when is_binary(id) <- Keyword.get(opts, :id),
         directory when is_binary(directory) <- Keyword.get(opts, :record_dir),
         true <- Path.type(directory) == :absolute do
      {:ok, [id: id, provider: Snakepit.Worker.Systemd,
        provider_options: Keyword.put(Keyword.get(opts, :provider_options, []), :record_dir, directory)]}
    else
      _ -> {:error, :unsupported_owned_profile}
    end
  end
end
