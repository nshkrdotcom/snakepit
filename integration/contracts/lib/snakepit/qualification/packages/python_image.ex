defmodule Snakepit.Qualification.Packages.PythonImage do
  @moduledoc "Pinned native Python image and selected Windows virtual environment."

  def capture!(executable, platform \\ :os.type()) do
    executable = absolute!(executable)

    if match?({:win32, _}, platform) and
         String.downcase(Path.basename(Path.dirname(executable))) == "scripts" do
      config = Path.join(Path.dirname(Path.dirname(executable)), "pyvenv.cfg")
      text = bytes!(config, 65_536)
      [[_, home]] = Regex.scan(~r/^[\t ]*home[\t ]*=[\t ]*([^\r\n]*)/m, text)

      [[_, "false"]] =
        Regex.scan(
          ~r/^[\t ]*include-system-site-packages[\t ]*=[\t ]*([^\r\n]*)/m,
          String.downcase(text)
        )

      home = home |> String.trim() |> absolute!()
      program = Path.join(home, "python.exe") |> absolute!()

      %{
        "path" => program,
        "sha256" => hash!(program),
        "pyvenv_cfg" => %{"path" => config, "sha256" => digest(text)}
      }
    else
      %{"path" => executable, "sha256" => hash!(executable), "pyvenv_cfg" => nil}
    end
  end

  def verify!(executable, expected) do
    actual = capture!(executable)
    true = actual == expected
    actual
  end

  def launch!(executable, image, environment) do
    :ok = validate!(image)
    _ = verify!(executable, image)

    true =
      is_list(environment) and
        Enum.all?(environment, fn {key, _} -> String.downcase(key) != "__pyvenv_launcher__" end)

    environment =
      if image["pyvenv_cfg"],
        do: [{"__PYVENV_LAUNCHER__", executable} | environment],
        else: environment

    {image["path"], environment}
  end

  def validate!(image) do
    true = is_map(image) and Enum.sort(Map.keys(image)) == ~w(path pyvenv_cfg sha256)
    true = route?(image["path"])
    true = digest?(image["sha256"])

    if config = image["pyvenv_cfg"] do
      true = is_map(config) and Enum.sort(Map.keys(config)) == ~w(path sha256)
      true = route?(config["path"])
      true = digest?(config["sha256"])
    end

    :ok
  end

  defp hash!(path), do: path |> bytes!(536_870_912) |> digest()
  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
  defp digest?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  defp route?(value),
    do:
      is_binary(value) and byte_size(value) in 1..4096 and
        (String.starts_with?(value, "/") or Regex.match?(~r/\A[A-Za-z]:[\\\/]/, value))

  defp bytes!(path, maximum) do
    _ = absolute!(path)
    %{type: :regular, size: size} = File.lstat!(path)
    true = size in 1..maximum
    value = File.open!(path, [:read, :binary], fn io -> IO.binread(io, maximum + 1) end)
    true = is_binary(value) and byte_size(value) == size
    value
  end

  defp absolute!(path) do
    true = is_binary(path) and Path.type(path) == :absolute and byte_size(path) in 1..4096
    path = Path.expand(path)

    Enum.reduce(Path.split(path), "", fn part, parent ->
      current = if parent == "", do: part, else: Path.join(parent, part)
      true = File.lstat!(current).type != :symlink
      current
    end)

    path
  end
end
