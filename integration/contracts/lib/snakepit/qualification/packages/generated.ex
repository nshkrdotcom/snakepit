defmodule Snakepit.Qualification.Packages.Generated do
  @moduledoc false
  alias Snakepit.Qualification.Packages.Files

  @runtime_graphs ~w(runtime-only direct independent both-providers pooled-independent external-service)

  defp copy!(source, digest, destination) do
    unless Files.digest?(digest) and Path.type(source) == :absolute,
      do: Files.fail("generated artifact needs an absolute path and exact digest")

    body = Files.read(source)
    unless Files.sha(body) == digest, do: Files.fail("generated artifact pin mismatch")
    File.mkdir_p!(Path.dirname(destination))
    File.write!(destination, body, [:exclusive])
    Files.artifact(destination)
  end

  def prepare!(host_input, output) do
    Files.verify_artifact!(host_input)
    original = Files.read_json(host_input["path"])
    generated = Map.fetch!(original, "generated")

    unless Enum.sort(Map.keys(generated)) == ~w(python rust),
      do: Files.fail("both actual generated language consumers are required")

    {generated, artifacts} =
      Enum.map_reduce(generated, [], fn {language, input}, all ->
        for key <-
              ~w(module wrapper_path wrapper_sha256 exports_path exports_sha256 release_id profile calls),
            do: _ = Map.fetch!(input, key)

        unless input["exports_sha256"] == input["release_id"] and
                 Files.digest?(input["release_id"]),
               do: Files.fail("generated exports/release identity mismatch")

        base = Path.join([output, "generated", language])

        wrapper =
          copy!(input["wrapper_path"], input["wrapper_sha256"], Path.join(base, "wrapper.ex"))

        exports =
          copy!(input["exports_path"], input["exports_sha256"], Path.join(base, "exports.json"))

        profile = input["profile"]

        manifest =
          copy!(
            Map.fetch!(profile, "manifest"),
            Map.fetch!(profile, "manifest_sha256"),
            Path.join(base, "deployment.json")
          )

        profile =
          profile |> Map.put("manifest", manifest["path"]) |> Map.put("exports", exports["path"])

        derived =
          input
          |> Map.put("wrapper_path", wrapper["path"])
          |> Map.put("exports_path", exports["path"])
          |> Map.put("profile", profile)

        {{language, derived}, [wrapper, exports, manifest | all]}
      end)

    derived = Map.put(original, "generated", Map.new(generated))
    authoring = Map.fetch!(original, "authoring")

    unless Enum.sort(Map.keys(authoring)) == ~w(python rust),
      do: Files.fail("both actual authoring inventory consumers are required")

    {authoring, artifacts} =
      Enum.map_reduce(authoring, artifacts, fn {language, input}, all ->
        inventory =
          copy!(
            Map.fetch!(input, "inventory_path"),
            Map.fetch!(input, "inventory_sha256"),
            Path.join([output, "generated", language, "authoring-inventory.json"])
          )

        {{language, Map.put(input, "inventory_path", inventory["path"])}, [inventory | all]}
      end)

    derived = Map.put(derived, "authoring", Map.new(authoring))

    {derived, artifacts} =
      case Map.fetch(original, "runtime_config_path") do
        :error ->
          {derived, artifacts}

        {:ok, path} ->
          config =
            copy!(
              path,
              Map.fetch!(original, "runtime_config_sha256"),
              Path.join(output, "generated/runtime.exs")
            )

          {Map.put(derived, "runtime_config_path", config["path"]), [config | artifacts]}
      end

    destination = Path.join(output, "prepared-host-inputs.json")
    Files.write_json(destination, derived)

    %{
      "input" => Files.artifact(destination),
      "artifacts" => artifacts,
      "original_sha256" => host_input["sha256"]
    }
  end

  def stage!(host_inputs, root, graph, native) do
    input =
      Files.read_json(host_inputs)
      |> Map.put("native_selection", %{
        "mode" => graph["native_mode"],
        "variant" => native["variant"],
        "target" => native["target"]
      })

    input =
      if graph["name"] in @runtime_graphs do
        generated =
          Map.new(input["generated"], fn {language, info} ->
            destination = Path.join([root, "lib", "generated_" <> language <> ".ex"])
            copy!(info["wrapper_path"], info["wrapper_sha256"], destination)
            {language, Map.put(info, "wrapper_path", destination)}
          end)

        Map.put(input, "generated", generated)
      else
        input
      end

    if graph["name"] in ~w(direct independent both-providers pooled-independent) and
         input["runtime_config_path"] do
      copy!(
        input["runtime_config_path"],
        input["runtime_config_sha256"],
        Path.join([root, "config", "runtime.exs"])
      )
    end

    if graph["name"] in ~w(direct independent both-providers pooled-independent remote-only) do
      unless graph["native_mode"] in ~w(none source prebuilt) and
               native["variant"] in ~w(full lean),
             do: Files.fail("unreviewed native consumer configuration")

      File.mkdir_p!(Path.join(root, "config"))
      # These preparation choices exist before dependency compilation. Runtime
      # credentials/namespaces remain in the separately pinned runtime.exs file.
      File.write!(
        Path.join([root, "config", "config.exs"]),
        "import Config\nconfig :sub, :native, :#{graph["native_mode"]}\nconfig :sub, :native_variant, :#{native["variant"]}\n",
        [:exclusive]
      )
    end

    derived = Path.join(root, "witness-inputs.json")
    Files.write_json(derived, input)
    derived
  end
end
