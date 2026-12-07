defmodule GraceConvergence.Handoff do
  @moduledoc """
  The heart of the system: **moving stateful workers from the node that is leaving to a surviving
  node**, one at a time, until none remain or time runs out.

  For each worker, a single "handoff" means: read its state -> stop the local process -> recreate
  that process on the survivor node with the same state. The transfer is *throttled* (rate-limited)
  so that different loads can be simulated.

  The most important part to understand: if the `deadline` is reached before the backlog is cleared,
  the function returns `{:timeout, remaining}`. This is exactly what happens when the grace is too
  short — the handoff is cut off, and the workers (along with their state) still held locally are
  lost when the node is killed. That is the "state loss" the controller aims to prevent.

  Two handoff modes (config `:handoff_mode`):
    * `:basic` (default) — read the state with an ordinary call, then stop the worker. A request the
      worker serves between the read and the stop is acknowledged to its client but is not in the
      copied state, so it is lost. `harness/concurrency.exs` measures how often that happens.
    * `:quiesced` — suspend the worker first (`:sys.suspend/2`), then read its state
      (`:sys.get_state/2`, a system message a suspended process still answers), then stop it.
      Requests that arrive after the suspend wait in the mailbox and are never acknowledged; their
      callers get an exit when the worker stops and retry against the new copy. Every update that
      was acknowledged is therefore in the copied state.

  Workers the loop reaches but cannot carry over (state unreadable, no survivor accepts the
  placement) are counted with `Probe.record_lost/1` and logged; they are not re-created with fresh
  state, which would hide the loss.
  """
  require Logger
  alias GraceConvergence.{Workers, Probe}

  # The local supervisor where workers are hosted on this node.
  @sup GraceConvergence.WorkerSup

  @doc """
  Hands off all local workers. `deadline_ms` bounds the total wait time; `rate_limit`
  (workers/second, or `nil`) bounds the transfer rate. Returns `:ok` when complete, or
  `{:timeout, remaining_backlog}` if the deadline runs out first.
  """
  @spec drain(non_neg_integer(), number() | nil | :env) :: :ok | {:timeout, non_neg_integer()}
  def drain(deadline_ms, rate_limit \\ nil) do
    # Mark the start of the drain so the probe does not mismeasure the rate against a previous drain.
    Probe.mark_drain_start()
    # Start the loop, with an absolute deadline = now + deadline_ms.
    loop(now_ms() + deadline_ms, rate_limit)
  end

  # Recursive drain loop. Each pass checks three conditions (evaluated in order by `cond`).
  defp loop(deadline, rate_limit) do
    cond do
      # (1) Local backlog is already 0 -> finished successfully.
      Workers.local_count() == 0 ->
        :ok

      # (2) Deadline has passed -> stop and report how many workers are still left behind (lost).
      now_ms() >= deadline ->
        {:timeout, Workers.local_count()}

      # (3) Still have time and still have workers -> move one, then repeat.
      true ->
        case Workers.local() do
          [{id, pid} | _] ->
            case handoff_one(id, pid) do
              # Moved (or counted as lost): if there is a rate_limit, sleep so the rate ≈ rate_limit/second.
              # `:env` re-reads :handoff_rate_limit on every handoff (to emulate a mid-drain slowdown).
              r when r in [:ok, :lost] ->
                rate = if rate_limit == :env,
                         do: Application.get_env(:grace_convergence, :handoff_rate_limit),
                         else: rate_limit

                if rate, do: Process.sleep(max(1, trunc(1000 / rate)))

              # No survivor to target: wait briefly then try again.
              :no_survivor ->
                Process.sleep(100)
            end

            loop(deadline, rate_limit)

          # Empty list (race with cleanup): treat as done.
          [] ->
            :ok
        end
    end
  end

  # Moves a SINGLE worker (key `id`, process `pid`): read the state, stop the local copy (this
  # frees the key in the registry so it can be re-registered on the survivor), then place it on the
  # survivor. If one survivor rejects it repeatedly, TRY ANOTHER survivor first before giving up, so
  # that a single misbehaving node does not immediately cause state loss.
  defp handoff_one(id, pid) do
    case Workers.survivor() do
      # No peer to target at all.
      nil ->
        :no_survivor

      _ ->
        mode = Application.get_env(:grace_convergence, :handoff_mode, :basic)
        state = read_state(mode, pid)                    # 1. read the worker state first
        _ = DynamicSupervisor.terminate_child(@sup, pid) # 2. stop the local copy

        case state do
          # 3a. Unreadable state: the worker died or did not answer. Count it, do not fake it.
          nil ->
            Logger.error("handoff #{inspect(id)}: STATE LOST -- state could not be read")
            Probe.record_lost(1)
            :lost

          # 3b. Place it on a survivor, failing over to another survivor if one rejects it.
          state ->
            place_with_failover(id, state, 3)
        end
    end
  end

  # Out of survivor attempts: the state is truly lost. Log an explicit ERROR (not just a warning)
  # and count it, so this loss is visible in the probe and in the experiment results.
  defp place_with_failover(id, _state, 0) do
    Logger.error("handoff #{inspect(id)}: STATE LOST -- no survivor accepted placement")
    Probe.record_lost(1)
    :lost
  end

  defp place_with_failover(id, state, survivors_left) do
    case Workers.survivor() do
      nil ->
        Logger.error("handoff #{inspect(id)}: STATE LOST -- no survivor available")
        Probe.record_lost(1)
        :lost

      target ->
        case place(id, state, target, 20) do
          :ok -> :ok
          # failed at this target after several attempts -> try another (random) survivor
          :retry -> place_with_failover(id, state, survivors_left - 1)
        end
    end
  end

  # Places the worker on `target`. Returns `:ok` if it lands, or `:retry` if it fails after
  # `tries` attempts (the caller then tries another survivor). Last argument = remaining attempts.
  defp place(_id, _state, _target, 0), do: :retry

  defp place(id, state, target, tries) do
    case Workers.start_on(target, id, state) do
      # Success and actually landed on the target node -> record one handoff in the probe.
      {:ok, p} when node(p) == target ->
        Probe.record_handoff(1)
        :ok

      # Registry rejects with {:already_started, p}: the entry of the local worker just killed
      # sometimes lingers briefly in the CRDT, so the start is treated as "already exists". If that
      # process `p` really is alive on the target, treat it as success; otherwise wait for the CRDT
      # to settle then retry.
      {:error, {:already_started, p}} ->
        if node(p) == target and remote_alive?(p) do
          Probe.record_handoff(1)
          :ok
        else
          Process.sleep(50)
          place(id, state, target, tries - 1)
        end

      # Any other result (e.g. landed on the wrong node / a transient error) -> wait briefly, retry.
      _other ->
        Process.sleep(50)
        place(id, state, target, tries - 1)
    end
  end

  # Checks whether process `pid` (on another node) is still alive, via RPC to its owning node.
  defp remote_alive?(pid), do: :rpc.call(node(pid), Process, :alive?, [pid]) == true

  # Reads the worker state safely. If the worker dies/times out first, return `nil` rather than crash.
  # :basic  -> an ordinary call; the worker keeps serving requests until it is stopped.
  # :quiesced -> suspend first, so nothing the worker acknowledges after the read can be missed.
  defp read_state(:quiesced, pid) do
    :ok = :sys.suspend(pid, 1_000)
    :sys.get_state(pid, 1_000)
  catch
    _, _ -> nil
  end

  defp read_state(_basic, pid) do
    GenServer.call(pid, :state, 1_000)
  catch
    _, _ -> nil
  end

  # Monotonic clock in milliseconds (never goes backwards — ideal for measuring elapsed time).
  defp now_ms, do: System.monotonic_time(:millisecond)
end
