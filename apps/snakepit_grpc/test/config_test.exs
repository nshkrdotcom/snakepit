defmodule Snakepit.GRPC.ConfigTest do
  use ExUnit.Case, async: false
  alias Snakepit.GRPC.Config

  setup do
    previous = Application.fetch_env(:grpc, :max_message_length)
    Application.put_env(:grpc, :max_message_length, 8_388_603)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:grpc, :max_message_length, value)
        :error -> Application.delete_env(:grpc, :max_message_length)
      end
    end)

    :ok
  end

  defp options,
    do: [endpoint: "127.0.0.1:50051", worker_id: "worker", token_file: "/configured/token"]

  test "insecure mode must be explicit literal loopback" do
    assert {:error, _} = Config.validate(options())
    assert {:ok, _} = Config.validate(options() ++ [insecure_loopback: true])

    assert {:error, _} =
             Config.validate(
               Keyword.merge(options(), endpoint: "localhost:50051", insecure_loopback: true)
             )

    assert {:error, _} =
             Config.validate(
               Keyword.merge(options(), endpoint: "192.0.2.1:50051", insecure_loopback: true)
             )

    assert {:error, _} =
             Config.validate(
               Keyword.merge(options(),
                 endpoint: "http://127.0.0.1:50051",
                 insecure_loopback: true
               )
             )
  end

  test "TLS cannot disable certificate verification" do
    assert {:ok, _} = Config.validate(options() ++ [tls: [cacertfile: "/configured/ca.pem"]])

    assert {:error, _} =
             Config.validate(options() ++ [tls: [verify: :verify_none, cacertfile: "/ca"]])

    assert {:error, _} =
             Config.validate(options() ++ [tls: [cacertfile: "/ca", certfile: "/client"]])
  end

  test "host global receive limit must be explicit and finite" do
    Application.delete_env(:grpc, :max_message_length)

    assert {:error, %{code: :transport_limit_required}} =
             Config.validate(options() ++ [insecure_loopback: true])

    Application.put_env(:grpc, :max_message_length, 67_108_864)
    assert {:ok, _} = Config.validate(options() ++ [insecure_loopback: true])
    Application.put_env(:grpc, :max_message_length, :infinity)
    assert {:error, _} = Config.validate(options() ++ [insecure_loopback: true])
  end
end
