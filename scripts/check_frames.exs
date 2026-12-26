# Standalone differential qualification. No processes or builds in default tests.
Code.require_file("../core/snakepit/lib/snakepit/core/frame.ex", __DIR__)

defmodule FrameQualification do
  import Bitwise
  alias Snakepit.Core.Frame
  @root Path.expand("..", __DIR__)

  def run([seed_text, rust, python]) do
    seed = String.to_integer(seed_text)

    vectors =
      File.read!(Path.join(@root, "contracts/frame-vectors.json"))
      |> JSON.decode!()
      |> Map.fetch!("vectors")

    requests = Map.new(vectors, &{&1["name"], &1["frame_hex"]})

    rows =
      Enum.map(vectors, fn v ->
        context = v["context"] || %{}

        %{
          "name" => v["name"],
          "frame_hex" => v["frame_hex"],
          "linked" => Map.get(context, "qualified_linked_custody", true),
          "request_hex" => requests[context["matching_request"]],
          "expected" => v["expected"] == "accept"
        }
      end)

    {mutations, _} =
      Enum.map_reduce(1..512, :rand.seed_s(:exsss, {seed, 17, 29}), fn number, rng ->
        {index, rng} = :rand.uniform_s(length(rows), rng)
        row = Enum.at(rows, index - 1)
        frame = Base.decode16!(row["frame_hex"], case: :mixed)
        {changed, rng} = mutate(frame, rng)

        {Map.merge(row, %{
           "name" => "seed-#{seed}-mutation-#{number}",
           "frame_hex" => Base.encode16(changed, case: :lower),
           "expected" => nil
         }), rng}
      end)

    rows = rows ++ mutations
    input = Enum.map_join(rows, "\n", &JSON.encode!/1) <> "\n"

    path =
      Path.join(
        System.tmp_dir!(),
        "snakepit-frames-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
      )

    File.write!(path, input, [:exclusive])

    try do
      rust_rows = probe(rust, [path], length(rows))

      python_rows =
        probe(python, ["-B", "python/tests/test_frames.py", "--probe", path], length(rows), [
          {"PYTHONPATH", Path.join(@root, "python/src")}
        ])

      for {row, index} <- Enum.with_index(rows) do
        opts = [linked: row["linked"], request: request(row["request_hex"])]
        result = Frame.decode(Base.decode16!(row["frame_hex"], case: :mixed), opts)
        accepted = match?({:ok, _}, result)
        if not is_nil(row["expected"]) and row["expected"] != accepted, do: fail(row, "corpus")

        if accepted do
          {:ok, value} = result

          unless Frame.decode(Frame.encode(value), opts) === result,
            do: fail(row, "Elixir roundtrip")
        end

        verify_probes(row, index, accepted, result, opts, rust_rows, python_rows)
      end

      IO.puts(
        "Elixir,Rust,Python: #{length(rows)} cases; seed=#{seed}; input_sha256=#{Base.encode16(:crypto.hash(:sha256, input), case: :lower)}"
      )
    after
      File.rm!(path)
    end
  end

  def run(_),
    do: raise(ArgumentError, "usage: elixir scripts/check_frames.exs SEED RUST_PROBE PYTHON")

  defp verify_probes(row, index, accepted, result, opts, rust_rows, python_rows) do
    for {lang, outcomes} <- [{"Rust", rust_rows}, {"Python", python_rows}] do
      reply = elem(outcomes, index)
      unless reply["accepted"] == accepted, do: fail(row, lang <> " acceptance")

      if accepted and
           Frame.decode(Base.decode16!(reply["frame_hex"], case: :mixed), opts) !== result,
         do: fail(row, lang <> " roundtrip")
    end
  end

  defp request(nil), do: nil

  defp request(hex) do
    {:ok, value} = Frame.decode(Base.decode16!(hex, case: :mixed), linked: true)
    value
  end

  defp mutate(frame, rng) do
    n = byte_size(frame)
    {action, rng} = :rand.uniform_s(5, rng)

    limit =
      case action do
        3 -> n + 1
        5 -> min(n, 8)
        _ -> n
      end

    {offset, rng} = :rand.uniform_s(max(1, limit), rng)
    {value, rng} = :rand.uniform_s(256, rng)
    offset = offset - 1

    changed =
      mutate_at(action, frame, offset, value, n)

    {changed, rng}
  end

  defp mutate_at(action, frame, offset, value, n) do
    case action do
      4 ->
        frame <> <<value - 1>>

      3 ->
        binary_part(frame, 0, offset) <> <<value - 1>> <> binary_part(frame, offset, n - offset)

      _ when n == 0 ->
        <<value - 1>>

      _ ->
        <<head::binary-size(^offset), byte, tail::binary>> = frame

        case action do
          1 -> head <> <<bxor(byte, 1 <<< rem(value - 1, 8))>> <> tail
          2 -> head <> tail
          5 -> head <> <<value - 1>> <> tail
        end
    end
  end

  defp probe(exe, args, count, env \\ []) do
    path = if File.regular?(exe), do: Path.expand(exe), else: System.find_executable(exe)
    unless path, do: raise("missing codec probe: #{exe}")
    {output, 0} = System.cmd(path, args, cd: @root, env: env)
    replies = String.split(output, "\n", trim: true) |> Enum.map(&JSON.decode!/1)
    true = length(replies) == count
    List.to_tuple(replies)
  end

  defp fail(row, message), do: raise("#{message}: #{row["name"]} frame=#{row["frame_hex"]}")
end

FrameQualification.run(System.argv())
