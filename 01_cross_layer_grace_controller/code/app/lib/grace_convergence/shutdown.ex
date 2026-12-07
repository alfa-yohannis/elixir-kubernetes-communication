defmodule GraceConvergence.Shutdown do
  @moduledoc """
  **Termination hook**: the part that runs when the pod is about to be stopped.

  In Kubernetes the kubelet runs the container's `preStop` hook *before* it sends SIGTERM. Our
  `preStop` hook calls `POST /drain`, which lands in `drain_and_await/0`: the node marks itself as
  draining (so `/healthz` reports not-ready), hands its workers off, and only then returns, which lets
  the kubelet go on to SIGTERM. `terminate/2` runs the same drain again when the VM is stopped by
  SIGTERM, so a stop that did not go through the hook (for example `System.stop/0` in the BEAM-only
  experiments) still hands off; after a completed `preStop` drain it finds nothing left to move.

  Policy choices (config `:grace_policy`) decide how long the hook keeps draining:
    * `:until_done`    -> drain until the backlog is empty, bounded only by `:hook_cap` seconds
                          (default 600). Used in Kubernetes: the deadline that matters is the grace the
                          coordinator gave the DELETE, which the kubelet enforces.
    * `:m3`            -> stop draining after the grace computed from this node's own probe
                          (`Grace.compute/2`); used by the BEAM-only experiments, where nothing
                          external enforces a deadline.
    * `:prestop_sleep` -> fixed grace of `:static_grace` seconds (mimics the common preStop sleep)
    * `:static30`      -> fixed grace of 30 seconds (the Kubernetes default)
    * `:static300`     -> fixed grace of 300 seconds (over-provisioned/safe but slow)

  Every drain logs two lines with wall-clock milliseconds (`HOOK event=drain_begin|drain_end`, and
  `TERM event=...` for the SIGTERM path) so that a trace can line them up with the Kubernetes events
  recorded by `k8s/k8s_recorder.py`.
  """
  use GenServer
  require Logger
  alias GraceConvergence.{Grace, Probe, Handoff}

  @draining_key {__MODULE__, :draining}

  @doc "Starts the hook process and registers it under this module's name."
  def start_link(_opts), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @doc "Runs the drain synchronously (used by tests and by the preStop path)."
  @spec drain_and_await() :: map()
  def drain_and_await, do: GenServer.call(__MODULE__, {:drain, :hook}, :infinity)

  @doc "True once a drain has started on this node (readiness turns false from then on)."
  @spec draining?() :: boolean()
  def draining?, do: :persistent_term.get(@draining_key, false)

  @doc "Clears the draining flag (used between BEAM-only experiment scenarios)."
  def reset_draining, do: :persistent_term.put(@draining_key, false)

  @impl true
  def init(_) do
    # `trap_exit` turns exit signals into ordinary messages so the `terminate/2` callback below runs
    # at shutdown — that is where we run the drain before the process actually dies.
    Process.flag(:trap_exit, true)
    {:ok, %{}}
  end

  @impl true
  # An explicit drain request (the POST /drain endpoint) -> run the drain and reply with the result.
  def handle_call({:drain, source}, _from, s), do: {:reply, do_drain(source), s}
  # Old message shape, kept for callers that still send a bare :drain.
  def handle_call(:drain, _from, s), do: {:reply, do_drain(:hook), s}

  @impl true
  # Called when the process is stopped (SIGTERM -> application stop): drain whatever is left.
  def terminate(_reason, _s) do
    log(:term, "begin", "backlog=#{GraceConvergence.Workers.local_count()}")
    r = do_drain(:term)
    log(:term, "end", "lost=#{r.lost}")
    :ok
  end

  # Shared drain logic: determine policy & grace, log, then run the handoff within that grace bound.
  defp do_drain(source) do
    :persistent_term.put(@draining_key, true)
    cfg = Application.get_all_env(:grace_convergence)
    policy = Keyword.get(cfg, :grace_policy, :m3)
    g_max = Keyword.get(cfg, :g_max, 120)
    rate_limit = Keyword.get(cfg, :handoff_rate_limit)
    reading = Probe.reading()

    # How many seconds the active policy lets this drain run.
    g_seconds = grace_for(policy, reading, cfg, g_max)

    log(source, "drain_begin",
      "policy=#{policy} limit_s=#{g_seconds} backlog=#{reading.backlog} rate=#{reading.rate_eps}/s")

    # Run the handoff with deadline = grace (in milliseconds). `Handoff.drain` returns :ok or
    # {:timeout, remaining} if the grace runs out first.
    lost_before = reading.lost
    result = Handoff.drain(g_seconds * 1000, rate_limit)
    after_reading = Probe.reading()
    unplaced = after_reading.lost - lost_before

    log(source, "drain_end",
      "result=#{inspect(result)} handed_off=#{after_reading.handed_off} unplaced=#{unplaced}")

    %{policy: policy, grace_s: g_seconds, result: result, lost: lost(result) + unplaced}
  end

  # Drain until done; the kubelet's deadline (the grace given to the DELETE) is the real bound.
  defp grace_for(:until_done, _r, cfg, _), do: Keyword.get(cfg, :hook_cap, 600)

  # Adaptive policy: grace computed from the probe reading via `Grace.compute/2`.
  defp grace_for(:m3, reading, cfg, g_max) do
    Grace.compute(reading,
      sigma: Keyword.get(cfg, :sigma, 5),
      g_min: Keyword.get(cfg, :g_min, 5),
      g_max: g_max,
      t_d: Keyword.get(cfg, :t_d, 1),
      fallback: g_max,
      rate_bias: Keyword.get(cfg, :rate_bias, 1.0)
    )
  end

  # Baseline policies (fixed grace, does not look at load) — for comparison in the experiments.
  defp grace_for(:prestop_sleep, _r, cfg, _), do: Keyword.get(cfg, :static_grace, 30)
  defp grace_for(:static30, _r, _cfg, _), do: 30
  defp grace_for(:static300, _r, _cfg, _), do: 300

  # Translates the drain result into a "number of workers lost": the remainder on timeout, or 0 if :ok.
  defp lost({:timeout, remaining}), do: remaining
  defp lost(:ok), do: 0

  # One trace line: "<HOOK|TERM> event=<e> t_ms=<wall-clock ms> node=<node> <details>".
  defp log(source, event, details) do
    tag = if source == :term, do: "TERM", else: "HOOK"

    Logger.info(
      "#{tag} event=#{event} t_ms=#{System.os_time(:millisecond)} node=#{Node.self()} #{details}"
    )
  end
end
