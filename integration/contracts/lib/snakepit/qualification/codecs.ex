defmodule Snakepit.Qualification.Codecs do
  @moduledoc "Seeded PG3 differential gate with durable replay and bounded failure reduction."
  import Bitwise
  alias Snakepit.Core.Frame
  alias Snakepit.Qualification.{Packages, Services}
  alias Packages.{Files, Command}
  @root Path.expand("../../../../..", __DIR__)
  @mutations 512
  @shrink_limit 64

  def run(host, output) do
    ctx = Services.prepare(host, output)
    wire = Enum.find(ctx.cargo, &(&1["name"] == "snakepit-wire"))
    target = Path.join([ctx.root, "rust-consumer", "src", "bin"])
    File.mkdir_p!(target)

    File.cp!(
      Path.join(wire["root"], "examples/frame_probe.rs"),
      Path.join(target, "frame_probe.rs")
    )

    env = [
      {"CARGO_HOME", Path.join(ctx.root, "cargo-home")},
      {"RUSTC", host["tools"]["rustc"]} | ctx.env
    ]

    {_, build} =
      Command.run!(
        host["tools"]["cargo"],
        [
          "build",
          "--frozen",
          "--bin",
          "frame_probe",
          "--target",
          ctx.target,
          "--target-dir",
          Path.join(ctx.root, "rust-default")
        ],
        Path.join(ctx.root, "rust-consumer"),
        env,
        ctx.logs
      )

    rust =
      Path.join([
        ctx.root,
        "rust-default",
        ctx.target,
        "debug",
        "frame_probe" <> if(match?({:win32, _}, :os.type()), do: ".exe", else: "")
      ])

    python_probe = Path.join(ctx.root, "python-frame-probe.py")
    File.cp!(Path.join(@root, "python/tests/test_frames.py"), python_probe)
    ctx = Map.merge(ctx, %{rust_probe: rust, python_probe: python_probe})
    vectors = Files.read_json(Path.join(@root, "contracts/frame-vectors.json"))["vectors"]
    cases = rows(vectors, host["seed"])
    input = Path.join(ctx.root, "cases.jsonl")
    write_rows(input, cases)

    observations =
      Enum.zip(cases, probe!(cases, input, ctx))
      |> Enum.map(fn {row, pair} -> assess(row, pair) end)

    failures = Enum.filter(observations, &(&1["failure"] != nil))
    Files.write_json(Path.join(ctx.root, "original-observations.json"), observations)

    reduction =
      case failures do
        [] -> nil
        [first | _] -> minimize(Enum.find(cases, &(&1["name"] == first["case_id"])), first, ctx)
      end

    for artifact <- ctx.cargo,
        do: Files.verify_inventory!(artifact["root"], artifact["inventory"])

    report = %{
      "schema" => "snakepit.foundation.codecs/1",
      "state" => if(failures == [], do: "executed_passed", else: "executed_failed"),
      "seed" => host["seed"],
      "mutations" => @mutations,
      "curated" => length(vectors),
      "cases" => length(cases),
      "case_ids" => Enum.map(cases, & &1["name"]),
      "input" => Files.artifact(input),
      "corpus" => Files.artifact(Path.join(@root, "contracts/frame-vectors.json")),
      "rust_probe" => Files.artifact(rust),
      "python_probe" => Files.artifact(python_probe),
      "build" => build,
      "observations" => observations,
      "failure_reduction" => reduction,
      "scope" =>
        "Elixir production codec, verified extracted Rust SDK and installed Python SDK; original failed cases retained"
    }

    path = Path.join(ctx.root, "codec-results.json")
    Files.write_json(path, report)

    if failures != [],
      do: Files.fail("codec failure; original cases and bounded reduction retained at #{path}")

    Files.artifact(path)
  end

  def rows(vectors, seed)
      when is_list(vectors) and is_integer(seed) and seed in 0..4_294_967_295 do
    requests = Map.new(vectors, &{&1["name"], &1["frame_hex"]})

    originals =
      Enum.map(vectors, fn vector ->
        context = vector["context"] || %{}

        %{
          "name" => vector["name"],
          "frame_hex" => vector["frame_hex"],
          "linked" => Map.get(context, "qualified_linked_custody", true),
          "request_hex" => requests[context["matching_request"]],
          "expected" => vector["expected"] == "accept"
        }
      end)

    unless originals != [] and length(Enum.uniq_by(originals, & &1["name"])) == length(originals),
      do: Files.fail("codec case names must be nonempty and unique")

    {mutated, _} =
      Enum.map_reduce(1..@mutations, :rand.seed_s(:exsss, {seed, 17, 29}), fn number, rng ->
        {index, rng} = :rand.uniform_s(length(originals), rng)
        row = Enum.at(originals, index - 1)
        {frame, rng} = mutate(Base.decode16!(row["frame_hex"], case: :mixed), rng)

        {Map.merge(row, %{
           "name" => "seed-#{seed}-mutation-#{number}",
           "frame_hex" => Base.encode16(frame, case: :lower),
           "expected" => nil
         }), rng}
      end)

    originals ++ mutated
  end

  defp probe!(rows, input, ctx) do
    end_at = Map.get(ctx, :probe_end, System.monotonic_time(:millisecond) + 60_000)

    {one, _} =
      Command.run!(
        ctx.rust_probe,
        [input],
        ctx.root,
        ctx.env,
        ctx.logs,
        max(0, end_at - System.monotonic_time(:millisecond))
      )

    {two, _} =
      Command.run!(
        ctx.python,
        ["-I", "-B", ctx.python_probe, "--probe", input],
        ctx.root,
        ctx.env,
        ctx.logs,
        max(0, end_at - System.monotonic_time(:millisecond))
      )

    Enum.zip(validate_probe!(one, rows), validate_probe!(two, rows))
  end

  def validate_probe!(output, rows) do
    replies = String.split(output, "\n", trim: true) |> Enum.map(&Files.json/1)

    unless length(replies) == length(rows),
      do: Files.fail("codec probe omitted or duplicated cases")

    Enum.zip(rows, replies)
    |> Enum.map(fn {row, reply} ->
      Files.keys!(
        reply,
        if(reply["accepted"] == true, do: ~w(accepted frame_hex name), else: ~w(accepted name))
      )

      unless reply["name"] == row["name"] and is_boolean(reply["accepted"]) and
               (not reply["accepted"] or
                  (is_binary(reply["frame_hex"]) and byte_size(reply["frame_hex"]) <= 16_777_224)),
             do: Files.fail("codec probe did not consume the exact case identity")

      reply
    end)
  end

  defp assess(row, {rust, python}) do
    opts = [linked: row["linked"], request: matching(row["request_hex"])]
    result = Frame.decode(Base.decode16!(row["frame_hex"], case: :mixed), opts)
    accepted = match?({:ok, _}, result)

    failures =
      Enum.flat_map([{"rust", rust}, {"python", python}], fn {language, reply} ->
        cond do
          accepted != reply["accepted"] ->
            [language <> ":acceptance"]

          accepted and
              Frame.decode(Base.decode16!(reply["frame_hex"], case: :mixed), opts) !== result ->
            [language <> ":semantic_roundtrip"]

          true ->
            []
        end
      end)

    failures =
      if not is_nil(row["expected"]) and row["expected"] != accepted,
        do: ["curated_oracle" | failures],
        else: failures

    failures =
      if accepted do
        {:ok, value} = result

        if Frame.decode(Frame.encode(value), opts) === result,
          do: failures,
          else: ["elixir:semantic_roundtrip" | failures]
      else
        failures
      end

    %{
      "case_id" => row["name"],
      "elixir" => accepted,
      "rust" => rust["accepted"],
      "python" => python["accepted"],
      "failure" => if(failures == [], do: nil, else: failures)
    }
  end

  defp minimize(row, failure, ctx) do
    selected = Enum.find(failure["failure"], &(&1 != "curated_oracle"))

    if selected == nil do
      # Deleting bytes changes the independently authored acceptance oracle.
      %{
        "state" => "fixed_curated_case",
        "original" => row,
        "reason" => "retain the exact authored oracle"
      }
    else
      bytes = Base.decode16!(row["frame_hex"], case: :mixed)
      finish = System.monotonic_time(:millisecond) + 120_000

      {minimum, count} =
        reduce(bytes, 2, 0, finish, fn candidate, number ->
          current = %{
            row
            | "name" => row["name"] <> "-reduce-#{number}",
              "frame_hex" => Base.encode16(candidate, case: :lower),
              "expected" => nil
          }

          input = Path.join(ctx.root, "reduce-#{number}.jsonl")
          write_rows(input, [current])
          [pair] = probe!([current], input, Map.put(ctx, :probe_end, finish))
          selected in (assess(current, pair)["failure"] || [])
        end)

      path = Path.join(ctx.root, "minimized.jsonl")

      write_rows(path, [
        %{
          row
          | "name" => row["name"] <> "-minimized",
            "frame_hex" => Base.encode16(minimum, case: :lower),
            "expected" => nil
        }
      ])

      %{
        "state" => "bounded_reduction",
        "predicate" => selected,
        "attempts" => count,
        "limit" => @shrink_limit,
        "original_bytes" => byte_size(bytes),
        "remaining_bytes" => byte_size(minimum),
        "minimum" => Files.artifact(path)
      }
    end
  end

  defp reduce(bytes, _, count, _, _) when count >= @shrink_limit or byte_size(bytes) <= 1,
    do: {bytes, count}

  defp reduce(bytes, partitions, count, finish, predicate) do
    if System.monotonic_time(:millisecond) >= finish do
      {bytes, count}
    else
      width = max(1, div(byte_size(bytes) + partitions - 1, partitions))

      result =
        Enum.reduce_while(
          Enum.take_every(Enum.to_list(0..(byte_size(bytes) - 1)), width),
          {nil, count},
          fn offset, {_, n} ->
            if n >= @shrink_limit or System.monotonic_time(:millisecond) >= finish do
              {:halt, {nil, n}}
            else
              length = min(width, byte_size(bytes) - offset)

              candidate =
                binary_part(bytes, 0, offset) <>
                  binary_part(bytes, offset + length, byte_size(bytes) - offset - length)

              if predicate.(candidate, n + 1),
                do: {:halt, {candidate, n + 1}},
                else: {:cont, {nil, n + 1}}
            end
          end
        )

      case result do
        {nil, n} when width == 1 -> {bytes, n}
        {nil, n} -> reduce(bytes, min(byte_size(bytes), partitions * 2), n, finish, predicate)
        {shorter, n} -> reduce(shorter, max(2, partitions - 1), n, finish, predicate)
      end
    end
  end

  defp matching(nil), do: nil

  defp matching(hex) do
    {:ok, request} = Frame.decode(Base.decode16!(hex, case: :mixed), linked: true)
    request
  end

  defp write_rows(path, rows),
    do: File.write!(path, Enum.map(rows, &[JSON.encode!(&1), "\n"]), [:exclusive])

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

    {changed, rng}
  end
end
