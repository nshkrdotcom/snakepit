# Test-only JSON-lines adapter over the production frame codec.
Code.require_file("../core/snakepit/lib/snakepit/core/frame.ex", __DIR__)

for line <- IO.stream(:stdio, :line) do
  row = JSON.decode!(line)

  request =
    case row["request_hex"] do
      nil ->
        nil

      text ->
        {:ok, frame} = Base.decode16(text, case: :mixed)
        {:ok, request} = Snakepit.Core.Frame.decode(frame, linked: true)
        request
    end

  result =
    with {:ok, frame} <- Base.decode16(row["frame_hex"], case: :mixed),
         {:ok, value} <-
           Snakepit.Core.Frame.decode(frame, linked: row["linked"], request: request) do
      %{accepted: true, frame_hex: Base.encode16(Snakepit.Core.Frame.encode(value), case: :lower)}
    else
      :error -> %{accepted: false}
    end

  IO.puts(JSON.encode!(result))
end
