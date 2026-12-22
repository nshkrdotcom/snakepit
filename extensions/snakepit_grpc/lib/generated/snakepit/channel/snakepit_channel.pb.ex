defmodule Snakepit.Channel.Frame do
  @moduledoc false

  use Protobuf,
    full_name: "snakepit.channel.Frame",
    protoc_gen_elixir_version: "0.17.1",
    syntax: :proto3

  field :protocol, 1, type: :uint32
  field :body, 2, type: :bytes
end

defmodule Snakepit.Channel.Endpoint.Service do
  @moduledoc false

  use GRPC.Service, name: "snakepit.channel.Endpoint", protoc_gen_elixir_version: "0.17.1"

  rpc :Hello, Snakepit.Channel.Frame, Snakepit.Channel.Frame

  rpc :Invoke, Snakepit.Channel.Frame, Snakepit.Channel.Frame

  rpc :Close, Snakepit.Channel.Frame, Snakepit.Channel.Frame

  rpc :Renew, Snakepit.Channel.Frame, Snakepit.Channel.Frame
end

defmodule Snakepit.Channel.Endpoint.Stub do
  @moduledoc false

  use GRPC.Stub, service: Snakepit.Channel.Endpoint.Service
end
