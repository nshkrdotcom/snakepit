ExUnit.start()

defmodule Snakepit.Pool.TestSignals do
  import ExUnit.Assertions

  def await(pool, check) do
    trace = :trace.session_create(:pool_observation, self(), [])

    try do
      1 = :trace.process(trace, pool, true, [:receive])
      observe(pool, check, System.monotonic_time(:millisecond) + 10_000)
    after
      :trace.session_destroy(trace)
    end
  end

  defp observe(pool, check, deadline) do
    state = :sys.get_state(pool)

    if check.(state) do
      state
    else
      receive do
        {:trace, ^pool, :receive, message}
        when not (is_tuple(message) and tuple_size(message) == 3 and elem(message, 0) == :system) ->
          observe(pool, check, deadline)
      after
        max(0, deadline - System.monotonic_time(:millisecond)) ->
          flunk("pool state did not converge")
      end
    end
  end
end
