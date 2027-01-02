defmodule Snakepit.PackageClosureTest do
  use ExUnit.Case, async: true
  alias Snakepit.Qualification.Packages

  alias Snakepit.Qualification.Packages.{
    Cargo,
    Command,
    Files,
    Hex,
    Generated,
    Native,
    PythonImage
  }

  @graphs Path.expand("../qualification/packages/graphs.json", __DIR__)

  defp temporary do
    path =
      Path.join(
        Path.expand(System.tmp_dir!()),
        "snake-package-#{Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)}"
      )

    File.mkdir!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  defp inputs do
    graph = Files.read_json(@graphs)

    sources =
      Map.new(
        ~w(sub snakepit snakebridge),
        &{&1,
         %{"source_sha256" => Files.tree_hash([]), "files" => [], "mode_evidence" => "fixture"}}
      )

    graph =
      update_in(
        graph,
        ["witnesses"],
        &Enum.map(&1, fn w -> Map.put(w, "sha256", Files.sha("fixture")) end)
      )

    Map.merge(graph, %{
      "schema" => "snake.packages.inputs/1",
      "sources" => sources,
      "tools" =>
        Map.new(
          ~w(cargo mix python cargo_version mix_version python_version hex_version),
          fn name ->
            value =
              cond do
                name == "hex_version" ->
                  "2.8.0"

                name in ~w(cargo mix python) ->
                  Path.join(Path.expand(System.tmp_dir!()), "unused-" <> name)

                true ->
                  "fixture-unused"
              end

            {name, value}
          end
        ),
      "native" => %{
        "target" => "x86_64-unknown-linux-gnu",
        "variant" => "full",
        "mode" => "source",
        "bundle" => nil
      },
      "host_inputs" => %{"path" => "/unused", "bytes" => 0, "sha256" => Files.sha("")},
      "external" =>
        Map.new(
          ~w(cargo_registry hex_home wheels runtime_wheels build_requirements runtime_requirements),
          &{&1, []}
        )
    })
  end

  test "the closed package graph rejects omissions, duplicate owners and broad coordinated requirements" do
    original = inputs()
    :ok = Packages.validate_inputs!(original)

    mutations = [
      Map.put(original, "graphs", tl(original["graphs"])),
      put_in(original, ["packages", "hex"], tl(original["packages"]["hex"])),
      put_in(original, ["packages", "cargo"], [
        "snakepit-wire",
        "snakepit-wire",
        "snakebridge-guest"
      ]),
      put_in(original, ["sources", "sub", "source_sha256"], String.duplicate("0", 64)),
      update_in(original, ["packages", "hex"], fn packages ->
        Enum.map(packages, fn p ->
          if p["name"] == "snakebridge",
            do: put_in(p, ["requirements", "snakepit", "requirement"], "~> 0.15"),
            else: p
        end)
      end)
    ]

    for altered <- mutations,
        do: assert_raise(ArgumentError, fn -> Packages.validate_inputs!(altered) end)
  end

  test "each package command has a closed parser before operational admission" do
    parser = Mix.Tasks.Snakepit.Packages

    commands = [
      {"inputs", ~w(repositories configuration output)},
      {"prepare", ~w(repositories inputs output)},
      {"export", ~w(artifacts output)},
      {"verify", ~w(artifacts output)},
      {"check-result", ~w(artifacts results repositories)}
    ]

    for {command, names} <- commands do
      args = Enum.flat_map(names, &["--" <> &1, "/fixture/" <> &1])
      assert length(parser.options!(command, args)) == length(names)

      for invalid <- [
            tl(args),
            Enum.drop(args, 2),
            args ++ [hd(args), "/second"],
            args ++ ["positional"],
            args ++ ["--undeclared", "/value"]
          ] do
        assert_raise Mix.Error, fn -> parser.options!(command, invalid) end
      end
    end

    assert_raise Mix.Error, fn ->
      parser.options!("export", [
        "--artifacts",
        "/fixture",
        "--output",
        "/out",
        "--repositories",
        "/source"
      ])
    end

    assert parser.options!("verify", [
             "--artifacts",
             "/fixture",
             "--output",
             "/out",
             "--graph",
             "remote-only",
             "--host-inputs",
             "/host"
           ])[:graph] == "remote-only"
  end

  test "Cargo projection expands authoritative inherited metadata and preserves the actual lint/feature values" do
    root = temporary()
    member = Path.join(root, "crates/guest")
    File.mkdir_p!(member)

    File.write!(Path.join(root, "Cargo.toml"), """
    [workspace]
    [workspace.package]
    edition = "2021"
    license = "MIT"
    [workspace.lints.rust]
    unsafe_code = "deny"
    [workspace.dependencies]
    snakepit-wire = { version = "=0.15.0", path = "crates/wire", features = ["inherited"] }
    """)

    source = Path.join(member, "Cargo.toml")

    File.write!(source, """
    [package]
    name = "snakepit-guest"
    version = "0.15.0"
    edition.workspace = true
    license.workspace = true
    [lints]
    workspace = true
    [dependencies]
    snakepit-wire = { workspace = true, features = ["local"] }
    """)

    projected =
      Cargo.manifest(%{
        "name" => "snakepit-guest",
        "version" => "0.15.0",
        "manifest_path" => source
      })

    {:ok, parsed} = Toml.decode(projected)
    assert parsed["package"]["edition"] == "2021"
    assert parsed["lints"]["rust"]["unsafe_code"] == "deny"
    assert parsed["dependencies"]["snakepit-wire"]["path"] == "../snakepit-wire"
    assert parsed["dependencies"]["snakepit-wire"]["version"] == "=0.15.0"
    assert Enum.sort(parsed["dependencies"]["snakepit-wire"]["features"]) == ~w(inherited local)
    refute Map.has_key?(parsed, "workspace")
  end

  test "Cargo metadata comparison detects semantic edits which a copied-file count cannot detect" do
    base = %{
      "name" => "snakepit-wire",
      "version" => "0.15.0",
      "edition" => "2021",
      "license" => "MIT",
      "features" => %{"tls" => ["dep:rustls"]},
      "dependencies" => [
        %{"name" => "serde_json", "req" => "^1", "optional" => false, "features" => []}
      ],
      "targets" => [%{"name" => "snakepit_wire", "kind" => ["lib"], "crate_types" => ["lib"]}]
    }

    :ok =
      Cargo.compare_metadata!([base], [
        Map.put(base, "manifest_path", "different-private-staging-path")
      ])

    for changed <- [
          put_in(base, ["features", "tls"], []),
          put_in(base, ["dependencies", Access.at(0), "req"], "^2"),
          put_in(base, ["targets", Access.at(0), "kind"], ["bin"])
        ] do
      assert_raise ArgumentError, fn -> Cargo.compare_metadata!([base], [changed]) end
    end
  end

  test "normalized SDK manifests reject paths and overrides in inline and target dependency forms" do
    manifest = """
    [package]
    name = "snakebridge-guest"
    version = "0.19.0"
    [dependencies]
    snakepit-guest = { version = "=0.15.0", default-features = false }
    """

    assert :ok == Cargo.validate_normalized!(manifest, "snakebridge-guest")

    for suffix <- [
          "\n[target.'cfg(windows)'.dependencies]\nsnakepit-wire = { version = '=0.15.0', path = '../wire' }\n",
          "\n[build-dependencies]\nhelper = { version = '1', git = 'https://invalid.example/helper' }\n",
          "\n[dev-dependencies]\nsnakepit-wire = { version = '^0.15.0' }\n"
        ] do
      assert_raise ArgumentError, fn ->
        Cargo.validate_normalized!(manifest <> suffix, "snakebridge-guest")
      end
    end

    assert_raise ArgumentError, fn ->
      Cargo.validate_normalized!("patch = { crates-io = {} }\n" <> manifest, "snakebridge-guest")
    end

    assert_raise ArgumentError, fn ->
      Cargo.validate_normalized!("workspace = {}\n" <> manifest, "snakebridge-guest")
    end
  end

  test "Python native-image input pins retain the actual config and reject environment aliases" do
    root = temporary()
    scripts = Path.join(root, "Scripts")
    File.mkdir!(scripts)
    base = Path.join(root, "base")
    File.mkdir!(base)
    launcher = Path.join(scripts, "python.exe")
    image = Path.join(base, "python.exe")
    # Explicit non-executed parser fixtures, never native interpreter artifacts.
    File.write!(launcher, "redirector validator fixture")
    File.write!(image, "native-image validator fixture")
    config = Path.join(root, "pyvenv.cfg")
    File.write!(config, "home = " <> base <> "\ninclude-system-site-packages = false\n")
    expected = PythonImage.capture!(launcher, {:win32, :nt})

    assert expected == %{
             "path" => image,
             "sha256" => Files.sha(File.read!(image)),
             "pyvenv_cfg" => %{"path" => config, "sha256" => Files.sha(File.read!(config))}
           }

    plain = PythonImage.capture!(image)

    for key <- ["__PYVENV_LAUNCHER__", "__pyvenv_launcher__"] do
      assert_raise MatchError, fn -> PythonImage.launch!(image, plain, [{key, launcher}]) end
    end

    File.write!(
      config,
      "home = " <> base <> "\nhome = " <> base <> "\ninclude-system-site-packages = false\n"
    )

    assert_raise MatchError, fn -> PythonImage.capture!(launcher, {:win32, :nt}) end
  end

  test "an override never hides a missing Hex requirement or incorrect optional flag" do
    package = %{
      "name" => "snakebridge",
      "version" => "0.19.0",
      "requirements" => %{
        "snakepit" => %{"requirement" => "0.15.0", "optional" => false}
      }
    }

    metadata = %{
      "name" => "snakebridge",
      "app" => "snakebridge",
      "version" => "0.19.0",
      "licenses" => ["MIT"],
      "files" => ["README.md", "LICENSE", "lib/bridge.ex"],
      "requirements" => %{
        "snakepit" => %{"app" => "snakepit", "requirement" => "0.15.0", "optional" => false}
      }
    }

    :ok = Hex.validate_metadata!(metadata, package, ~w(snakepit snakebridge))

    for bad <- [
          Map.put(metadata, "requirements", %{}),
          put_in(metadata, ["requirements", "snakepit", "optional"], true),
          put_in(metadata, ["requirements", "snakepit", "requirement"], "~> 0.15")
        ] do
      assert_raise ArgumentError, fn ->
        Hex.validate_metadata!(bad, package, ~w(snakepit snakebridge))
      end
    end
  end

  test "Hex selected closures include required providers and exclude unselected optional packages" do
    artifacts = [
      %{"name" => "base", "metadata" => %{"requirements" => %{}}},
      %{
        "name" => "owner",
        "metadata" => %{
          "requirements" => %{"base" => %{"optional" => false}, "pool" => %{"optional" => true}}
        }
      },
      %{"name" => "pool", "metadata" => %{"requirements" => %{}}}
    ]

    assert Hex.closure!(%{"packages" => ["base", "owner"]}, artifacts) == ["base", "owner"]
    assert_raise ArgumentError, fn -> Hex.closure!(%{"packages" => ["owner"]}, artifacts) end

    assert_raise ArgumentError, fn ->
      Hex.closure!(%{"packages" => ["base", "owner", "owner"]}, artifacts)
    end
  end

  test "detached Bridge witness joins one actual graph record and retains its semantic observations" do
    observations =
      for language <- ~w(python rust) do
        calls = Enum.map(~w(copied retain borrow release stale close_scope), &%{"id" => &1})

        %{
          "observations" => %{"language" => language, "calls" => calls, "no_sub" => true},
          "conversation_cleanup" => %{"state" => "complete"},
          "process_custody" => "external_owner"
        }
      end

    result = %{
      "schema" => "snakebridge.artifact-result/1",
      "graph" => "external-service",
      "status" => "passed",
      "observations" => observations
    }

    encoded = JSON.encode!(result)

    assert Hex.witness_result!("compiler diagnostic\n" <> encoded <> "\n", "external-service") ==
             result

    for output <- [
          "no result\n",
          encoded <> "\n" <> encoded,
          JSON.encode!(Map.put(result, "graph", "runtime-only")),
          JSON.encode!(Map.put(result, "status", "failed")),
          JSON.encode!(Map.put(result, "observations", nil))
        ] do
      assert_raise ArgumentError, fn -> Hex.witness_result!(output, "external-service") end
    end
  end

  test "pinned real Hex build/readback preserves metadata, source bytes and declared executable intent" do
    assert Code.ensure_loaded?(Elixir.Hex.Tar)
    assert Elixir.Hex.version() == "2.8.0"
    mix = System.find_executable("mix") || raise("actual Mix executable required")

    for declared <- [true, false] do
      root = temporary()
      File.mkdir!(Path.join(root, "bin"))
      File.write!(Path.join(root, "bin/probe"), "#!/bin/sh\nexit 0\n")
      File.write!(Path.join(root, "README.md"), "Artifact reader fixture\n")
      File.write!(Path.join(root, "LICENSE"), "MIT fixture notice\n")

      File.write!(Path.join(root, "mix.exs"), """
      defmodule ReaderFixture.MixProject do
        use Mix.Project
        def project, do: [app: :reader_fixture, version: "0.15.0", description: "Pinned artifact reader fixture",
          deps: [], package: [licenses: ["MIT"], links: %{"Source" => "https://example.invalid/fixture"},
          files: ["mix.exs", "README.md", "LICENSE", "bin/probe"], executables: #{inspect(if declared, do: ["bin/probe"], else: [])}]]
      end
      """)

      intent =
        Files.inventory(root)
        |> Enum.map(fn entry ->
          Map.put(entry, "mode", if(entry["path"] == "bin/probe", do: "0o755", else: "0o644"))
        end)

      archive = Path.join(root, "fixture.tar")

      Command.run!(
        mix,
        ["hex.build", "--output", archive],
        root,
        [
          {"MIX_ENV", "package"},
          {"MIX_DEPS_PATH", nil},
          {"MIX_BUILD_PATH", nil},
          {"HEX_OFFLINE", "1"}
        ],
        Path.join(root, "logs")
      )

      readback = Hex.unpack!(archive, Path.join(root, "extracted"))

      :ok =
        Hex.validate_metadata!(
          readback["metadata"],
          %{"name" => "reader_fixture", "version" => "0.15.0", "requirements" => %{}},
          ["reader_fixture"]
        )

      assert readback["outer_checksum"] == Files.sha(Files.read(archive))

      assert Enum.find(readback["container_inventory"], &(&1["path"] == "bin/probe"))["mode"] ==
               if(declared, do: "0o755", else: "0o644")

      if declared do
        assert :ok == Hex.validate_projection!(readback["container_inventory"], intent)
      else
        assert_raise ArgumentError, fn ->
          Hex.validate_projection!(readback["container_inventory"], intent)
        end
      end
    end
  end

  test "authoring inventories and generated consumers remain usable after original input files are removed" do
    root = temporary()
    source = Path.join(root, "original-inputs")
    File.mkdir!(source)

    asset = fn name, body ->
      path = Path.join(source, name)
      File.write!(path, body)
      {path, Files.sha(body)}
    end

    {wrapper, wrapper_hash} = asset.("wrapper.ex", "defmodule FixtureGenerated do\nend\n")
    {exports, exports_hash} = asset.("exports.json", "{}\n")
    {manifest, manifest_hash} = asset.("deployment.json", "{\"fixture\":true}\n")
    {inventory, inventory_hash} = asset.("inventory.json", "{\"source_identity\":\"retained\"}\n")

    generated =
      Map.new(
        ~w(python rust),
        &{&1,
         %{
           "module" => "FixtureGenerated",
           "wrapper_path" => wrapper,
           "wrapper_sha256" => wrapper_hash,
           "exports_path" => exports,
           "exports_sha256" => exports_hash,
           "release_id" => exports_hash,
           "profile" => %{"manifest" => manifest, "manifest_sha256" => manifest_hash},
           "calls" => []
         }}
      )

    authoring =
      Map.new(
        ~w(python rust),
        &{&1,
         %{
           "inventory_path" => inventory,
           "inventory_sha256" => inventory_hash,
           "frontend" => "linked",
           "preferred" => [],
           "deployment_policy" => %{},
           "plan_id" => "fixture"
         }}
      )

    input = Path.join(source, "inputs.json")
    Files.write_json(input, %{"generated" => generated, "authoring" => authoring})
    capsule = Path.join(root, "capsule")
    File.mkdir!(capsule)
    prepared = Generated.prepare!(Files.artifact(input), capsule)
    File.rm_rf!(source)
    Enum.each(prepared["artifacts"], &Files.verify_artifact!/1)
    consumer = Path.join(root, "consumer")
    File.mkdir!(consumer)

    staged =
      Generated.stage!(
        prepared["input"]["path"],
        consumer,
        %{"name" => "authoring", "native_mode" => "none"},
        %{"variant" => "full", "target" => "x86_64-unknown-linux-gnu"}
      )
      |> Files.read_json()

    for {_, info} <- staged["authoring"] do
      assert String.starts_with?(info["inventory_path"], capsule <> "/")
      assert Files.sha(Files.read(info["inventory_path"])) == inventory_hash
    end

    refute File.exists?(Path.join(consumer, "lib"))
  end

  test "unsafe paths, case-folded parents and mutated extracted bytes refuse before consumer work" do
    for paths <- [["../x"], ["A/x", "a/y"], ["A", "a"], ["x", "x/y"], ["CON.txt"], ["x:stream"]],
        do: assert_raise(ArgumentError, fn -> Files.unique!(paths) end)

    root = temporary()
    File.write!(Path.join(root, "sdk.rs"), "approved")
    inventory = Files.inventory(root)
    File.write!(Path.join(root, "sdk.rs"), "altered")
    assert_raise ArgumentError, fn -> Files.verify_inventory!(root, inventory) end
  end

  test "native packaging copies exactly sixteen pinned helper assets and catches changed bytes before staging" do
    source = temporary()

    products =
      for product <- ~w(subd subd_ind),
          target <-
            ~w(x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu x86_64-pc-windows-msvc aarch64-pc-windows-msvc),
          variant <- ~w(full lean) do
        # These are explicit synthetic packaging bytes, not native executables or
        # signature evidence. The installation witness must execute real assets.
        bytes = "synthetic packaging fixture #{product}/#{target}/#{variant}"
        digest = Files.sha(bytes)
        suffix = if String.ends_with?(target, "-windows-msvc"), do: ".exe", else: ""
        name = "#{product}-#{target}-#{variant}-#{digest}#{suffix}"
        File.write!(Path.join(source, name), bytes)

        %{
          "product" => product,
          "target" => target,
          "variant" => variant,
          "name" => name,
          "sha256" => digest,
          "size" => byte_size(bytes)
        }
      end

    path = Path.join(source, "native-manifest.json")

    manifest = %{
      "schema" => "sub.native/2",
      "family_version" => "0.1.0",
      "protocol" => %{"major" => 3, "minor" => 0},
      "products" => products
    }

    Files.write_json(path, manifest)

    pin =
      Native.pin_bundle!(%{
        "directory" => source,
        "manifest_sha256" => Files.sha(Files.read(path))
      })

    output = temporary()
    prepared = Native.materialize!(pin, output)
    stage = temporary()
    staged = Native.stage!(prepared, stage)
    assert length(staged) == 17
    assert Enum.all?(staged, &String.starts_with?(&1["path"], "priv/bundle/"))
    assert Enum.count(staged, &(&1["mode"] == "0o755")) == 8
    :ok = Files.verify_inventory!(stage, staged)
    first_path = Path.join(source, hd(products)["name"])
    original = Files.read(first_path)
    File.write!(first_path, "changed after pin")
    assert_raise ArgumentError, fn -> Native.materialize!(pin, temporary()) end
    File.write!(first_path, original)

    for changed <- [
          Map.put(manifest, "products", tl(products)),
          Map.put(manifest, "products", [hd(products), hd(products) | Enum.drop(products, 2)]),
          put_in(manifest, ["products", Access.at(0), "name"], "native-manifest.json")
        ] do
      Files.write_json(path, changed)

      assert_raise ArgumentError, fn ->
        Native.pin_bundle!(%{
          "directory" => source,
          "manifest_sha256" => Files.sha(Files.read(path))
        })
      end
    end

    assert_raise ArgumentError, fn -> Native.validate_pin!(nil, "prebuilt") end
    assert :ok == Native.validate_pin!(nil, "source")
  end

  test "source-inaccessible verification rejects a still-live checkout before any child command" do
    root = temporary()
    source = Path.join(root, "source")
    File.mkdir!(source)
    receipt = Path.join(root, "artifacts.json")

    Files.write_json(receipt, %{
      "schema" => "snake.packages.artifacts/1",
      "state" => "packaged_not_verified",
      "source_roots" => [source],
      "staging_roots" => []
    })

    output = Path.join(root, "results")
    assert_raise ArgumentError, fn -> Packages.verify(receipt, "all", output) end
    refute File.exists?(Path.join(output, "results.json"))
    refute File.exists?(Path.join(output, "commands"))
  end
end
