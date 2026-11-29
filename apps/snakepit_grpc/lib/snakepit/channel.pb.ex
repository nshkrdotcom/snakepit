# Authored with the standard Protobuf/GRPC DSL. This is not claimed to be
# generated output: protoc was unavailable during authoring. The canonical
# schema is priv/proto/snakepit_channel.proto; run the schema equivalence gate.
defmodule Snakepit.Channel.Frame do
  @moduledoc false
  use Protobuf, syntax: :proto3

  field(:protocol, 1, type: :uint32)
  field(:body, 2, type: :bytes)
end

defmodule Snakepit.Channel.Endpoint.Service do
  @moduledoc false
  use GRPC.Service, name: "snakepit.channel.Endpoint"

  rpc(:Hello, Snakepit.Channel.Frame, Snakepit.Channel.Frame)
  rpc(:Invoke, Snakepit.Channel.Frame, Snakepit.Channel.Frame)
  rpc(:Close, Snakepit.Channel.Frame, Snakepit.Channel.Frame)
  rpc(:Renew, Snakepit.Channel.Frame, Snakepit.Channel.Frame)
end

defmodule Snakepit.Channel.Endpoint.Stub do
  @moduledoc false
  use GRPC.Stub, service: Snakepit.Channel.Endpoint.Service
end
