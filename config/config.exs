import Config

# This is a host-wide gRPC driver receive policy. A downstream application must
# choose its own finite policy; dependency config files are not imported by Mix.
config :grpc, max_message_length: 8_388_603
