defmodule GraceConvergence.Harness do
  @moduledoc """
  **Experiment driver**: the code that runs controlled scenarios on a 2-node BEAM cluster and
  records REAL measurements into maps/CSV (then plotted by `analysis/plot.py`).

  The basic pattern is always the same: for each scenario, start some number of stateful workers on
  THIS node (the node that will "leave"), run a drain under a given policy at a given handoff rate,
  then record: the chosen grace (seconds), the real drain time (ms), the backlog, and the number of
  workers LOST (handoff cut off because the grace was too short). Run on the leaving node of an
  already-connected 2-node cluster — see the scripts in `harness/`.

  Mapping to research questions (RQ): `run/2`+`run_sweep/3` -> RQ1/RQ2/RQ3, `rollout/4` -> RQ2,
  `overhead/1` -> RQ4, `scale/1` -> RQ6.
  """
  require Logger
  alias GraceConvergence.{Grace, Probe, Handoff, Workers}

  # The four policies compared: three fixed baselines + one adaptive (:m3).
  @policies [:static30, :static300, :prestop_sleep, :m3]

  @doc """
  Runs the matrix (policy x load). `loads` = `[%{backlog: B, rate: rho}, ...]`. For each
  combination of policy and load (repeated `repeats` times) runs one scenario. Returns a list of
  result rows (maps). Used for RQ1/RQ2/RQ3.
  """
  def run(loads, repeats \\ 1) do
    for load <- loads, policy <- @policies, rep <- 1..repeats do
      scenario(policy, load, rep)
    end
  end

  # Runs a SINGLE scenario: set policy & rate, clean up, start the backlog, compute grace, drain, measure.
  defp scenario(policy, %{backlog: backlog, rate: rate}, rep) do
    # Configure the policy and the handoff rate limit for this run.
    Application.put_env(:grace_convergence, :grace_policy, policy)
    Application.put_env(:grace_convergence, :handoff_rate_limit, rate)
    Probe.reset()
    cleanup()

    # Stack `backlog` workers on this node, then wait until they are all actually alive.
    Workers.start_many_local(backlog, "s#{policy}_#{backlog}_#{rate}_#{rep}_")
    wait_local(backlog)

    # Determine the grace (seconds) for this policy, then drain with deadline = grace and measure the drain time.
    grace_s = grace_for(policy)
    t0 = System.monotonic_time(:millisecond)
    result = Handoff.drain(grace_s * 1000, rate)
    drain_ms = System.monotonic_time(:millisecond) - t0

    # `lost` = how many workers were still left behind when the deadline expired (0 if handoff completed).
    lost =
      case result do
        {:timeout, remaining} -> remaining
        :ok -> 0
      end

    Logger.info("#{policy} B=#{backlog} rho=#{rate} grace=#{grace_s}s drain=#{drain_ms}ms lost=#{lost}")
    cleanup()

    # A single result row. `need_s` = backlog/rate = the "needed" handoff duration (for comparison).
    %{
      policy: policy,
      backlog: backlog,
      rate: rate,
      rep: rep,
      need_s: if(rate > 0, do: Float.round(backlog / rate, 1), else: 0.0),
      grace_s: grace_s,
      drain_ms: drain_ms,
      lost: lost,
      completed: result == :ok
    }
  end

  # Grace for the adaptive policy: computed from the probe reading via `Grace.compute/2`.
  defp grace_for(:m3) do
    cfg = Application.get_all_env(:grace_convergence)

    Grace.compute(Probe.reading(),
      sigma: cfg[:sigma],
      g_min: cfg[:g_min],
      g_max: cfg[:g_max],
      t_d: cfg[:t_d],
      fallback: cfg[:g_max]
    )
  end

  # Grace for the baseline policies (fixed value, does not look at load).
  defp grace_for(:prestop_sleep), do: Application.get_env(:grace_convergence, :static_grace, 30)
  defp grace_for(:static30), do: 30
  defp grace_for(:static300), do: 300

  # Clean up all workers on this node AND on all peers (via RPC), then wait for the total to return to 0.
  defp cleanup do
    Workers.stop_all()
    for n <- Node.list(), do: :rpc.call(n, Workers, :stop_all, [])
    wait_total(0)
  end

  # Wait (polling every 50 ms, at most `tries` times) until the LOCAL worker count >= `target`.
  defp wait_local(target, tries \\ 100) do
    cond do
      Workers.local_count() >= target -> :ok
      tries <= 0 -> :ok
      true -> Process.sleep(50); wait_local(target, tries - 1)
    end
  end

  # Wait until the TOTAL cluster-wide worker count <= `target` (e.g. 0 after cleanup).
  defp wait_total(target, tries \\ 60) do
    cond do
      Workers.count() <= target -> :ok
      tries <= 0 -> :ok
      true -> Process.sleep(50); wait_total(target, tries - 1)
    end
  end

  # ---- Load sweep with repeats (curve + confidence interval) — RQ1/RQ2 -------------------------
  @doc """
  Sweeps a range of handoff "needs" (`B = need*rate`), all policies, each `repeats` times.
  Adds `:need_target` to each row for the curve's x-axis.
  """
  def run_sweep(needs, rate, repeats) do
    for need <- needs, policy <- @policies, rep <- 1..repeats do
      scenario(policy, %{backlog: round(need * rate), rate: rate}, rep)
      |> Map.put(:need_target, need)
    end
  end

  # ---- End-to-end rolling-update time (K pods drained sequentially, paced) — RQ2 ---------------
  @doc "Models a rolling update of `pods` drained sequentially under one policy; measures total time."
  def rollout(policy, pods, backlog, rate) do
    Application.put_env(:grace_convergence, :grace_policy, policy)
    Application.put_env(:grace_convergence, :handoff_rate_limit, rate)
    t0 = mono()

    # For each "pod", start the backlog, drain, and accumulate the number of workers lost.
    lost =
      Enum.reduce(1..pods, 0, fn i, acc ->
        Probe.reset()
        cleanup()
        Workers.start_many_local(backlog, "r#{policy}#{i}_")
        wait_local(backlog)
        g = grace_for(policy)

        acc + (case Handoff.drain(g * 1000, rate) do
                 {:timeout, r} -> r
                 :ok -> 0
               end)
      end)

    cleanup()
    %{policy: policy, pods: pods, backlog: backlog, rate: rate, rollout_ms: mono() - t0, lost: lost}
  end

  # ---- Controller overhead (probe latency, memory per-worker, throughput) — RQ4 ----------------
  @doc "Measures controller overhead on this node: probe latency, memory per-worker, handoff throughput."
  def overhead(n \\ 200) do
    cleanup()
    # Probe latency: average time over 1000 readings (`:timer.tc` returns microseconds).
    {lat_us, _} = :timer.tc(fn -> for _ <- 1..1000, do: Probe.reading() end)

    # Memory per-worker: difference in total VM memory before/after starting `n` workers, divided by `n`.
    m0 = :erlang.memory(:total)
    Workers.start_many_local(n, "ov_")
    wait_local(n)
    mem_per_worker = (:erlang.memory(:total) - m0) / n

    # Raw handoff throughput: time to drain `n` workers without throttling -> processes/second.
    Application.put_env(:grace_convergence, :handoff_rate_limit, nil)
    Probe.reset()
    {ho_us, _} = :timer.tc(fn -> Handoff.drain(60_000, nil) end)
    cleanup()

    %{
      probe_latency_us: Float.round(lat_us / 1000, 2),
      mem_per_worker_bytes: round(mem_per_worker),
      handoff_throughput_eps: round(n / (ho_us / 1_000_000))
    }
  end

  # ---- Scalability: vary |H| then measure time/throughput/memory/grace — RQ6 -------------------
  @doc "For each backlog size, start that many workers then hand off all of them (without throttling)."
  def scale(sizes) do
    for h <- sizes do
      cleanup()
      Probe.reset()
      Application.put_env(:grace_convergence, :handoff_rate_limit, nil)

      # Measure the cost of starting `h` workers: start time and added memory (MiB).
      m0 = :erlang.memory(:total)
      t_start = mono()
      Workers.start_many_local(h, "sc#{h}_")
      start_ms = mono() - t_start
      mem_mb = Float.round((:erlang.memory(:total) - m0) / 1_048_576, 1)

      # Drain all of them with a large deadline (600 s); measure the drain time and effective throughput.
      grace_s = grace_for(:m3)
      t0 = mono()
      res = Handoff.drain(600_000, nil)
      drain_ms = max(mono() - t0, 1)

      lost = (case res do {:timeout, r} -> r; :ok -> 0 end)
      cleanup()

      %{
        backlog: h,
        start_ms: start_ms,
        mem_mb: mem_mb,
        grace_s: grace_s,
        drain_ms: drain_ms,
        throughput_eps: round(h / (drain_ms / 1000)),
        lost: lost
      }
    end
  end

  # ---- Comparison adaptive baseline: exponential-backoff grace (vs controller) -----------------
  @doc """
  A "reactive" adaptive baseline WITHOUT a model: start from `g_min`, then DOUBLE the grace every
  time the drain is cut off (lost>0), until loss-free or capped at `g_max`. This models an operator
  who only raises the grace AFTER seeing state loss — so every failed attempt genuinely loses
  state. Contrast with the model-based controller that gives the right grace immediately (lost=0 on
  the first pass). Returns a list of per-attempt rows (attempt, grace, lost).
  """
  def reactive_backoff(%{backlog: backlog, rate: rate}, g_min \\ 5, g_max \\ 120) do
    Application.put_env(:grace_convergence, :handoff_rate_limit, rate)

    # Stream.iterate produces g_min, 2*g_min, 4*g_min, ... (capped at g_max). reduce_while stops
    # at the first loss-free attempt, or once g_max has been reached.
    Enum.reduce_while(Stream.iterate(g_min, &min(&1 * 2, g_max)), [], fn g, rows ->
      cleanup()
      Probe.reset()
      Workers.start_many_local(backlog, "rx#{g}_")
      wait_local(backlog)

      lost = case Handoff.drain(g * 1000, rate) do {:timeout, r} -> r; :ok -> 0 end
      row = %{attempt: length(rows) + 1, grace_s: g, backlog: backlog, rate: rate, lost: lost}
      cleanup()

      if lost == 0 or g >= g_max, do: {:halt, rows ++ [row]}, else: {:cont, rows ++ [row]}
    end)
  end

  # Monotonic clock (ms) — a short alias used in many places above.
  defp mono, do: System.monotonic_time(:millisecond)

  @doc "Builds CSV text from result rows (maps) and an ordered list of columns (atoms)."
  def csv(rows, columns) do
    header = Enum.map_join(columns, ",", &Atom.to_string/1)
    body = Enum.map_join(rows, "\n", fn r -> Enum.map_join(columns, ",", &"#{Map.get(r, &1)}") end)
    header <> "\n" <> body <> "\n"
  end

  @doc "CSV (one row per run) for the original two-load matrix, with a fixed column order."
  def to_csv(rows) do
    csv(rows, [:policy, :backlog, :rate, :need_s, :grace_s, :drain_ms, :lost, :completed])
  end
end
