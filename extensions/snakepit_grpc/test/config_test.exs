defmodule Snakepit.GRPC.ConfigTest do
  use ExUnit.Case, async: true
  alias Snakepit.GRPC.Config

  defp validate(opts), do: Config.validate(opts, {:ok, 8_388_603})

  defp options,
    do: [endpoint: "127.0.0.1:50051", worker_id: "worker", token_file: "/configured/token"]

  test "insecure mode must be explicit literal loopback" do
    assert {:error, _} = validate(options())
    assert {:ok, _} = validate(options() ++ [insecure_loopback: true])

    assert {:error, _} =
             validate(
               Keyword.merge(options(), endpoint: "localhost:50051", insecure_loopback: true)
             )

    assert {:error, _} =
             validate(
               Keyword.merge(options(), endpoint: "192.0.2.1:50051", insecure_loopback: true)
             )

    assert {:error, _} =
             validate(
               Keyword.merge(options(),
                 endpoint: "http://127.0.0.1:50051",
                 insecure_loopback: true
               )
             )
  end

  test "TLS cannot disable certificate verification" do
    assert {:ok, _} = validate(options() ++ [tls: [cacertfile: "/configured/ca.pem"]])

    assert {:error, _} =
             validate(options() ++ [tls: [verify: :verify_none, cacertfile: "/ca"]])

    assert {:error, _} =
             validate(options() ++ [tls: [cacertfile: "/ca", certfile: "/client"]])
  end

  test "host global receive limit must be explicit and finite" do
    opts = options() ++ [insecure_loopback: true]
    assert {:error, %{code: :transport_limit_required}} = Config.validate(opts, :error)
    assert {:ok, _} = Config.validate(opts, {:ok, 67_108_864})
    assert {:error, _} = Config.validate(opts, {:ok, :infinity})
  end
end
