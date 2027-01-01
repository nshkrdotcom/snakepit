defmodule Snakepit.Qualification.ServiceCapacity do
  @moduledoc false
  use GenServer
  alias Snakepit.Qualification.Packages.Files
  @generation {__MODULE__, :generation}

  # One fixed VM-generation lane. Losing the lane does not create a new one.
  # Four possible table keys bound reserved, live, retiring and unresolved work
  # together, independently of the caller that happens to run the next case.
  def available!(deadline \\ now() + 1000) do
    %{owner: owner, table: table} = generation = generation!(deadline)

    if not Process.alive?(owner) or blocked?(generation) or :ets.info(table, :size) >= 4,
      do: Files.fail("original external-service owner capacity is retained; stop this runner")

    :ok
  end

  def reserve!(audit, deadline) do
    available!(deadline)
    generation = generation!(deadline)
    ticket = make_ref()
    retired = :atomics.new(2, signed: false)
    left!(deadline)
    slot = Enum.find(0..3, &:ets.insert_new(generation.table, {&1, ticket, self(), retired}))
    if is_nil(slot), do: Files.fail("four original external-service owners remain charged")

    claim =
      Map.merge(generation, %{
        slot: slot,
        ticket: ticket,
        caller: self(),
        audit: audit,
        deadline: deadline,
        retired: retired
      })

    send(generation.owner, {:reserve, claim})
    claim
  end

  def register!(claim, worker) do
    case GenServer.call(
           claim.owner,
           {:register, claim.ticket, self(), worker},
           left!(claim.deadline)
         ) do
      :ok ->
        left!(claim.deadline)
        :ok

      _ ->
        Files.fail("original service reservation refused activation")
    end
  end

  def acquired(claim, worker, pid), do: send(claim.owner, {:acquired, claim.ticket, worker, pid})

  def completed(claim, worker, result),
    do: send(claim.owner, {:completed, claim.ticket, worker, result})

  def retired?(claim), do: :atomics.get(claim.retired, 1) == 1

  def unresolved(claim) do
    # Immediate admission exclusion precedes the asynchronous diagnostic update.
    unless retired?(claim) do
      :atomics.put(claim.retired, 2, 1)
      :atomics.put(claim.closed, 1, 1)
      send(claim.owner, {:unresolved, claim.ticket})
    end

    :ok
  end

  def report do
    case :persistent_term.get(@generation, nil) do
      nil ->
        %{"state" => "clear", "capacity" => 4, "charged" => 0, "records" => []}

      %{owner: owner} ->
        if Process.alive?(owner),
          do: GenServer.call(owner, :report, 1000),
          else: %{"state" => "unresolved", "capacity" => 4, "charged" => nil, "records" => []}
    end
  catch
    _, _ -> %{"state" => "unresolved", "capacity" => 4, "charged" => nil, "records" => []}
  end

  defp generation!(deadline) do
    left!(deadline)

    case :persistent_term.get(@generation, nil) do
      nil ->
        owner =
          case GenServer.start(__MODULE__, nil, name: __MODULE__, timeout: left!(deadline)) do
            {:ok, owner} -> owner
            {:error, {:already_started, owner}} -> owner
            _ -> Files.fail("external-service capacity owner cannot start")
          end

        generation = GenServer.call(owner, :generation, left!(deadline))
        left!(deadline)

        if generation.owner == owner and Process.alive?(owner),
          do: generation,
          else: Files.fail("original external-service capacity generation differs")

      %{owner: owner} = generation ->
        if Process.alive?(owner),
          do: generation,
          else: Files.fail("original external-service VM generation is unresolved")
    end
  end

  @impl true
  def init(nil) do
    if :persistent_term.get(@generation, nil) != nil do
      {:stop, :original_generation_unresolved}
    else
      generation = %{
        owner: self(),
        table: :ets.new(__MODULE__, [:set, :public]),
        closed: :atomics.new(1, signed: false)
      }

      :persistent_term.put(@generation, generation)
      {:ok, %{generation: generation, jobs: %{}}}
    end
  end

  @impl true
  def handle_info({:reserve, claim}, state) do
    if :ets.lookup(state.generation.table, claim.slot) == [
         {claim.slot, claim.ticket, claim.caller, claim.retired}
       ] do
      job = %{
        claim: claim,
        caller_monitor: Process.monitor(claim.caller),
        worker: nil,
        monitor: nil,
        acquired: nil,
        result: nil,
        down: false,
        unresolved: false
      }

      {:noreply, put_in(state.jobs[claim.ticket], job)}
    else
      {:noreply, state}
    end
  end

  def handle_info({:acquired, ticket, worker, pid}, state) do
    case state.jobs[ticket] do
      %{worker: ^worker} -> {:noreply, put_in(state.jobs[ticket].acquired, pid)}
      _ -> {:noreply, state}
    end
  end

  def handle_info({:completed, ticket, worker, result}, state) do
    case state.jobs[ticket] do
      %{worker: ^worker} ->
        state = put_in(state.jobs[ticket].result, result)
        state = if result in [:retired, :not_acquired], do: state, else: fence(state, ticket)
        {:noreply, release(state, ticket)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:unresolved, ticket}, state), do: {:noreply, fence(state, ticket)}

  def handle_info({:DOWN, monitor, :process, worker, reason}, state) do
    case Enum.find(state.jobs, fn {_, job} -> job.monitor == monitor and job.worker == worker end) do
      {ticket, _} ->
        state = put_in(state.jobs[ticket].down, {worker, reason})

        state =
          if reason == :normal and state.jobs[ticket].result in [:retired, :not_acquired],
            do: state,
            else: fence(state, ticket)

        {:noreply, release(state, ticket)}

      nil ->
        case Enum.find(state.jobs, fn {_, job} -> job.caller_monitor == monitor end) do
          {ticket, _} -> {:noreply, fence(state, ticket)}
          nil -> {:noreply, state}
        end
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def handle_call(:generation, _, state), do: {:reply, state.generation, state}

  def handle_call(:report, _, state) do
    charged = :ets.info(state.generation.table, :size)

    rows =
      Enum.map(state.jobs, fn {_, job} ->
        %{
          "audit" => job.claim.audit,
          "os_pid" => job.acquired,
          "worker_live" => is_pid(job.worker) and Process.alive?(job.worker),
          "retained" => :atomics.get(job.claim.retired, 2) == 1,
          "owner_down_observed" => job.down != false
        }
      end)

    label =
      cond do
        blocked?(state.generation) -> "unresolved"
        charged == 0 -> "clear"
        true -> "live"
      end

    {:reply, %{"state" => label, "capacity" => 4, "charged" => charged, "records" => rows}, state}
  end

  def handle_call({:register, ticket, caller, worker}, {caller, _}, state) when is_pid(worker) do
    case state.jobs[ticket] do
      %{claim: %{caller: ^caller}, worker: nil, unresolved: false} = job ->
        if now() < job.claim.deadline and not blocked?(state.generation) do
          {:reply, :ok,
           put_in(state.jobs[ticket], %{job | worker: worker, monitor: Process.monitor(worker)})}
        else
          {:reply, :refused, fence(state, ticket)}
        end

      _ ->
        {:reply, :refused, state}
    end
  end

  def handle_call(_, _, state), do: {:reply, :refused, state}

  defp fence(state, ticket) do
    if state.jobs[ticket] do
      :atomics.put(state.jobs[ticket].claim.retired, 2, 1)
      :atomics.put(state.generation.closed, 1, 1)
      put_in(state.jobs[ticket].unresolved, true)
    else
      refresh(state)
    end
  end

  defp release(state, ticket) do
    case state.jobs[ticket] do
      %{down: {_worker, :normal}, result: result} = job
      when result in [:retired, :not_acquired] ->
        Process.demonitor(job.caller_monitor, [:flush])
        :atomics.put(job.claim.retired, 1, 1)

        :ets.delete_object(
          state.generation.table,
          {job.claim.slot, ticket, job.claim.caller, job.claim.retired}
        )

        send(job.claim.caller, {ticket, :capacity_retired})
        refresh(%{state | jobs: Map.delete(state.jobs, ticket)})

      _ ->
        state
    end
  end

  defp refresh(state) do
    # Clearing needs actual original retirement above. An unregistered reserved
    # slot or an unresolved original job continues to exclude new effects.
    blocked =
      :ets.info(state.generation.table, :size) != map_size(state.jobs) or
        Enum.any?(state.jobs, fn {_, job} ->
          :atomics.get(job.claim.retired, 2) == 1 or
            (not Process.alive?(job.claim.caller) and not retired?(job.claim))
        end)

    :atomics.put(state.generation.closed, 1, if(blocked, do: 1, else: 0))
    state
  end

  defp blocked?(generation) do
    :atomics.get(generation.closed, 1) != 0 or
      Enum.any?(:ets.tab2list(generation.table), fn {_, _, caller, flags} ->
        :atomics.get(flags, 1) == 0 and
          (:atomics.get(flags, 2) == 1 or not Process.alive?(caller))
      end)
  end

  defp left!(deadline) do
    remaining = deadline - now()
    if remaining <= 0, do: Files.fail("original service acquisition end elapsed")
    remaining
  end

  defp now, do: System.monotonic_time(:millisecond)
end
