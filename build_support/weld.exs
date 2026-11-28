version = "../apps/snakepit/VERSION" |> Path.expand(__DIR__) |> File.read!() |> String.trim()

[
  schema: 2,
  workspace: [root: "..", projects: ["apps/*"]],
  project_inputs: [
    "apps/snakepit": [[path: "VERSION", type: :file, roles: [:metadata], target: :relative]]
  ],
  artifacts: [
    snakepit: [
      layout: :flat,
      roots: ["apps/snakepit"],
      flat: [readme: "apps/snakepit/README.md"],
      package: [
        name: "snakepit",
        otp_app: :snakepit,
        version: version,
        elixir: "~> 1.18",
        description: "Foreign execution ownership contracts and local runtime skeleton",
        licenses: ["MIT"],
        links: %{"Source" => "https://github.com/nshkrdotcom/snakepit"},
        dev_deps: [{:ex_doc, "~> 0.40.5", only: :dev, runtime: false}]
      ],
      files: [docs: ["LICENSE"]],
      docs: [main: "readme"],
      verify: [hex_build: true, hex_publish_check: false]
    ]
  ]
]
