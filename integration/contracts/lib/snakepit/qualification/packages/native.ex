defmodule Snakepit.Qualification.Packages.Native do
  @moduledoc false
  alias Snakepit.Qualification.Packages.Files

  @targets ~w(x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu x86_64-pc-windows-msvc aarch64-pc-windows-msvc)

  def pin_bundle!(nil), do: nil

  def pin_bundle!(input) do
    Files.keys!(input, ~w(directory manifest_sha256))
    root = Files.checked_root!(input["directory"])
    manifest = Files.artifact(Path.join(root, "native-manifest.json"))

    unless Files.digest?(input["manifest_sha256"]) and
             manifest["sha256"] == input["manifest_sha256"] and manifest["bytes"] <= 65_536,
           do: Files.fail("prepared native helper manifest pin/size mismatch")

    document = Files.read_json(manifest["path"])

    unless document["schema"] == "sub.native/2" and document["family_version"] == "0.2.0" and
             document["protocol"] == %{"major" => 3, "minor" => 0},
           do: Files.fail("wrong prepared native bundle generation")

    entries = Map.fetch!(document, "products")

    expected =
      for product <- ~w(subd subd_ind),
          target <- @targets,
          variant <- ~w(full lean),
          do: {product, target, variant}

    unless is_list(entries) and length(entries) == 16 and
             Enum.sort(Enum.map(entries, &{&1["product"], &1["target"], &1["variant"]})) ==
               Enum.sort(expected),
           do:
             Files.fail(
               "Hex native bundle requires all sixteen helper target/variant entries; agent assets have a separate bundle"
             )

    Files.unique!(Enum.map(entries, & &1["name"]))

    products =
      Enum.map(entries, fn entry ->
        name = Files.safe!(entry["name"])
        suffix = if String.ends_with?(entry["target"], "-windows-msvc"), do: ".exe", else: ""

        expected_name =
          "#{entry["product"]}-#{entry["target"]}-#{entry["variant"]}-#{entry["sha256"]}#{suffix}"

        unless Path.basename(name) == name and name == expected_name and
                 Files.digest?(entry["sha256"]),
               do:
                 Files.fail(
                   "native helper asset must use its canonical content-addressed filename"
                 )

        artifact = Files.artifact(Files.within!(root, name))

        unless artifact["sha256"] == entry["sha256"] and artifact["bytes"] == entry["size"] and
                 artifact["bytes"] in 1..67_108_864,
               do: Files.fail("prepared native helper byte identity mismatch")

        mode = if String.ends_with?(entry["target"], "-windows-msvc"), do: "0o644", else: "0o755"
        %{"name" => name, "mode" => mode, "artifact" => artifact}
      end)
      |> Enum.sort_by(& &1["name"])

    # Sub's native manifest verifier remains the authority for installation,
    # capability and platform signature validation. This projection checks the
    # selected fixed packaging domain and actual sealed bytes before copying.
    %{"directory" => root, "manifest" => manifest, "products" => products}
  end

  def validate_pin!(nil, "source"), do: :ok

  def validate_pin!(nil, _),
    do: Files.fail("prebuilt package verification requires an actual prepared helper bundle")

  def validate_pin!(pin, _mode) do
    Files.keys!(pin, ~w(directory manifest products))
    Files.keys!(pin["manifest"], ~w(path bytes sha256))

    unless Path.type(pin["directory"]) == :absolute and is_list(pin["products"]) and
             length(pin["products"]) == 16,
           do: Files.fail("invalid native bundle input pin")

    for product <- pin["products"] do
      Files.keys!(product, ~w(name mode artifact))
      Files.safe!(product["name"])

      unless product["mode"] in ~w(0o644 0o755),
        do: Files.fail("invalid native helper executable intent")

      Files.keys!(product["artifact"], ~w(path bytes sha256))
    end

    :ok
  end

  def materialize!(nil, _output), do: nil

  def materialize!(pin, output) do
    observed =
      pin_bundle!(%{
        "directory" => pin["directory"],
        "manifest_sha256" => pin["manifest"]["sha256"]
      })

    unless observed == pin, do: Files.fail("prepared native inputs changed since pinning")
    root = Path.join(output, "prepared-native-helpers")
    Files.fresh!(root)

    artifacts = [
      %{"name" => "native-manifest.json", "mode" => "0o644", "artifact" => pin["manifest"]}
      | pin["products"]
    ]

    entries =
      Enum.map(artifacts, fn item ->
        Files.verify_artifact!(item["artifact"])
        body = Files.read(item["artifact"]["path"])
        target = Path.join(root, item["name"])
        File.write!(target, body, [:exclusive])
        File.chmod!(target, if(item["mode"] == "0o755", do: 0o755, else: 0o644))

        %{
          "path" => item["name"],
          "mode" => item["mode"],
          "bytes" => byte_size(body),
          "sha256" => Files.sha(body)
        }
      end)
      |> Enum.sort_by(& &1["path"])

    Files.verify_inventory!(root, entries)
    %{"root" => root, "inventory" => entries}
  end

  def stage!(nil, _stage), do: []

  def stage!(prepared, stage) do
    Files.verify_inventory!(prepared["root"], prepared["inventory"])
    destination = Path.join(stage, "priv/bundle")
    File.mkdir_p!(Path.dirname(destination))
    Files.fresh!(destination)

    Files.copy_files!(
      prepared["root"],
      destination,
      Enum.map(prepared["inventory"], & &1["path"])
    )

    Enum.map(
      prepared["inventory"],
      &Map.update!(&1, "path", fn path -> "priv/bundle/" <> path end)
    )
  end
end
