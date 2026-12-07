defmodule GraceConvergence.Probe do
  @moduledoc """
  **Convergence probe**: a small, read-only sensor that reports the runtime numbers the grace policy
  needs (see `GraceConvergence.Grace`).

  This is a `GenServer` — an OTP-style "server process" that holds private state and answers
  messages one at a time. Other processes talk to it through:
    * `GenServer.call/2`  – a *synchronous* request: the caller waits for a reply, and
    * `GenServer.cast/2`  – an *asynchronous* "fire and forget" message: the caller does not wait.

  The most important number it reports is `rate_eps`, the **handoff rate** achievable in processes
  per second. We estimate it with an *exponentially weighted moving average* (EWMA): a running
  average that gives more weight to recent samples than to old ones, so a momentary stall does not
  permanently corrupt the estimate. The EWMA formula:

      new_avg = alpha * latest_sample + (1 - alpha) * old_avg

  with `alpha` between 0 and 1 (here `0.3`). A larger `alpha` = reacts faster but is noisier.

  Before any handoff has been observed (so there is no measured rate yet), the probe reports the
  *configured* throughput (`:handoff_rate_limit`), the controller's initial guess about how fast
  handoff can proceed.
  """
  use GenServer
  alias GraceConvergence.Workers

  # EWMA smoothing factor: the weight given to the latest sample (0..1). 0.3 = fairly smooth.
  @alpha 0.3
  # The rate (processes/second) assumed before we have actually measured anything.
  @default_rate 1000.0

  @doc """
  Starts the probe and registers it under this module's name so callers can reach it without
  holding a PID. Called by the supervision tree; its argument is ignored.
  """
  def start_link(_opts), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @doc "Fetches the current probe reading (a map) synchronously. Used by the policy & the HTTP endpoint."
  @spec reading() :: map()
  def reading, do: GenServer.call(__MODULE__, :reading)

  @doc """
  Tells the probe that `n` workers were just handed off, so it can update the rate EWMA. This is a
  cast (asynchronous) because its caller — the handoff loop — must not be blocked just for bookkeeping.
  """
  def record_handoff(n \\ 1), do: GenServer.cast(__MODULE__, {:handoff, n, now_ms()})

  @doc """
  Marks the start of a drain. This clears the "last handoff time" so the first handoff of the new
  drain is not mismeasured against the previous drain's clock.
  """
  def mark_drain_start, do: GenServer.cast(__MODULE__, :drain_start)

  @doc "Resets the entire rate history to a clean state (used between experiment scenarios)."
  def reset, do: GenServer.call(__MODULE__, :reset)

  @doc """
  Records `n` workers whose state did not survive a handoff even though the handoff loop reached
  them: the state could not be read, or no survivor accepted the placement. These are losses that
  the "workers left behind at the deadline" count does not see, so the experiments add them.
  """
  def record_lost(n \\ 1), do: GenServer.cast(__MODULE__, {:lost, n})

  @doc """
  Records `n` workers the handoff found alive on this node but missing from the registry view, and
  therefore moved by pid (see `GraceConvergence.Handoff`). The experiments report the count.
  """
  def record_unlisted(n \\ 1), do: GenServer.cast(__MODULE__, {:unlisted, n})

  # --- GenServer callbacks (run inside the probe process) ----------------------------------------

  @impl true
  # Initial state: an empty, fresh measurement record. `{:ok, state}` starts the server.
  def init(_), do: {:ok, fresh()}

  @impl true
  # Answer a :reading request by assembling a report from the current state then replying with it.
  def handle_call(:reading, _from, s), do: {:reply, build_reading(s), s}
  # Answer a :reset request by replacing the state with a fresh record then replying :ok.
  def handle_call(:reset, _from, _s), do: {:reply, :ok, fresh()}

  @impl true
  # A handoff occurred at time `ts` for `n` workers: fold it into the rate EWMA.
  def handle_cast({:handoff, n, ts}, s) do
    rate =
      case s.last_ts do
        # First handoff since the drain began: no time difference to measure yet, use the old rate.
        nil ->
          s.rate_eps

        # Normal case: instantaneous rate = n workers / elapsed seconds = n * 1000 / (ts - prev) ms.
        # Blend it into the running average with the EWMA formula.
        prev when ts > prev ->
          @alpha * (n * 1000 / (ts - prev)) + (1 - @alpha) * s.rate_eps

        # Two events in the same millisecond (ts == prev): avoid a division by zero, use the old rate.
        _ ->
          s.rate_eps
      end

    # Store the new rate, record "now" as the last handoff time, and increment the worker count.
    {:noreply, %{s | rate_eps: rate, last_ts: ts, handed: s.handed + n}}
  end

  # Drain started: forget the last handoff timestamp (see `mark_drain_start/0`).
  def handle_cast(:drain_start, s), do: {:noreply, %{s | last_ts: nil}}

  # A handoff reached a worker but its state did not survive (see `record_lost/1`).
  def handle_cast({:lost, n}, s), do: {:noreply, %{s | lost: s.lost + n}}

  # A worker was alive here but missing from the registry view (see `record_unlisted/1`).
  def handle_cast({:unlisted, n}, s), do: {:noreply, %{s | unlisted: s.unlisted + n}}

  # --- private helpers ---------------------------------------------------------------------------

  # An empty state record: no rate yet, no timestamp yet, nothing handed off or lost yet.
  defp fresh, do: %{rate_eps: 0.0, last_ts: nil, handed: 0, lost: 0, unlisted: 0}

  # Assemble the public reading map from internal state plus a few direct cluster queries.
  defp build_reading(s) do
    # Backlog = how many stateful workers still remain on THIS node waiting to be moved.
    backlog = Workers.local_count()
    # Use the measured rate once available (> 0); otherwise use the configured rate.
    rate = if s.rate_eps > 0, do: s.rate_eps, else: configured_rate()

    %{
      node: Node.self(),
      backlog: backlog,
      rate_eps: Float.round(rate, 3),
      t_c_ms: convergence_ms(),
      in_flight: backlog,
      # "Converged" = either we are connected to another node, or there is nothing left to move.
      converged?: Node.list() != [] or backlog == 0,
      handed_off: s.handed,
      # workers the handoff reached but whose state did not survive (unreadable / unplaceable)
      lost: s.lost,
      # workers found alive here but missing from the registry view, moved by pid
      unlisted: s.unlisted,
      # true once the termination hook has started draining this node
      draining: GraceConvergence.Shutdown.draining?()
    }
  end

  # Handoff throughput from the application config, sanitized into a positive float.
  defp configured_rate do
    case Application.get_env(:grace_convergence, :handoff_rate_limit) do
      nil -> @default_rate
      r when is_number(r) and r > 0 -> r * 1.0
      _ -> @default_rate
    end
  end

  # Estimate the convergence time T_c. If the operator/admin sets a MEASURED value via the config
  # `:t_c_ms` (e.g. ~1500 ms from a Phoenix.Presence study), use it. Otherwise fall back to a rough
  # heuristic of ~50 ms per peer — a placeholder that, as noted in the moduledoc, should be replaced
  # with a real convergence signal in production.
  defp convergence_ms do
    case Application.get_env(:grace_convergence, :t_c_ms) do
      ms when is_number(ms) and ms >= 0 -> ms
      _ -> length(Node.list()) * 50
    end
  end

  # Reads the monotonic clock in milliseconds. "Monotonic" never goes backwards (unlike a wall
  # clock, which can jump when the system clock is adjusted), so it is ideal for measuring elapsed time.
  defp now_ms, do: System.monotonic_time(:millisecond)
end
