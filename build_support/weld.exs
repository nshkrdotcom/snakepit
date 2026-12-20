# Isolated Full fixture only. Shared OTP leaves must retain their owners in releases.
[
  schema: 2,
  workspace: [root: "..", projects: ["core/snakepit", "core/snakepit_core", "core/snakepit_worker",
    "core/snakepit_managed", "core/snakepit_pool", "extensions/snakepit_grpc"]],
  artifacts: [
    snakepit: [
      layout: :flat,
      roots: ["core/snakepit"],
      flat: [readme: "README.md"],
      inputs: [
        [path: "mix.exs", type: :file],
        [path: "build_support/weld.exs", type: :file]
      ],
      package: [
        name: "snakepit",
        otp_app: :snakepit,
        version: "1.0.0",
        elixir: "~> 1.18",
        description: "Composable foreign execution with local and remote worker endpoints",
        licenses: ["MIT"],
        links: %{"Source" => "https://github.com/nshkrdotcom/snakepit"},
        dev_deps: [{:ex_doc, "~> 0.40.5", only: :dev, runtime: false}]
      ],
      docs: [main: "readme", mermaid: true],
      files: [docs: ["LICENSE", "guides"]],
      verify: [hex_build: true, hex_publish_check: false]
    ]
  ]
]
