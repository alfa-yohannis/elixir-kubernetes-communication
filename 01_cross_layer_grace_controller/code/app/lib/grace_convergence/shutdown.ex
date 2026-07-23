defmodule GraceConvergence.Shutdown do
  @moduledoc """
  **Adaptive termination hook** — the part that runs right when the pod is about to be killed.

  During a graceful shutdown (or when `drain_and_await/0` is called explicitly by the preStop hook),
  it computes a grace window according to the configured policy, then drains & hands off within that
  window. The idea: use the grace time to actually complete the handoff, not just "sleep" for a
  number of seconds.

  Policy choices (config `:grace_policy`) — used to compare several strategies:
    * `:m3`            -> grace computed from the probe via `Grace.compute/2` (adaptive; our contribution)
    * `:prestop_sleep` -> fixed grace of `:static_grace` seconds (mimics the common preStop sleep)
    * `:static30`      -> fixed grace of 30 seconds (the Kubernetes default)
    * `:static300`     -> fixed grace of 300 seconds (over-provisioned/safe but slow)
  """
  use GenServer
  require Logger
  alias GraceConvergence.{Grace, Probe, Handoff}

  @doc "Starts the hook process and registers it under this module's name."
  def start_link(_opts), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @doc "Runs the drain synchronously (used by tests and by the SIGTERM/preStop path)."
  @spec drain_and_await() :: map()
  def drain_and_await, do: GenServer.call(__MODULE__, :drain, :infinity)

  @impl true
  def init(_) do
    # `trap_exit` turns exit signals into ordinary messages so the `terminate/2` callback below runs
    # at shutdown — that is where we run the drain before the process actually dies.
    Process.flag(:trap_exit, true)
    {:ok, %{}}
  end

  @impl true
  # An explicit :drain request (e.g. from the POST /drain endpoint) -> run the drain and reply with the result.
  def handle_call(:drain, _from, s), do: {:reply, do_drain(), s}

  @impl true
  # Called automatically when the process is stopped (e.g. SIGTERM): run the drain before saying goodbye.
  def terminate(_reason, _s) do
    do_drain()
    :ok
  end

  # Shared drain logic: determine policy & grace, log, then run the handoff within that grace bound.
  defp do_drain do
    cfg = Application.get_all_env(:grace_convergence)
    policy = Keyword.get(cfg, :grace_policy, :m3)
    g_max = Keyword.get(cfg, :g_max, 120)
    rate_limit = Keyword.get(cfg, :handoff_rate_limit)
    reading = Probe.reading()

    # Compute how many seconds of grace the active policy calls for.
    g_seconds = grace_for(policy, reading, cfg, g_max)

    Logger.info(
      "drain policy=#{policy} grace=#{g_seconds}s backlog=#{reading.backlog} rate=#{reading.rate_eps}/s"
    )

    # Run the handoff with deadline = grace (in milliseconds). `Handoff.drain` returns :ok or
    # {:timeout, remaining} if the grace runs out first.
    result = Handoff.drain(g_seconds * 1000, rate_limit)
    %{policy: policy, grace_s: g_seconds, result: result, lost: lost(result)}
  end

  # Adaptive policy: grace computed from the probe reading via `Grace.compute/2`.
  defp grace_for(:m3, reading, cfg, g_max) do
    Grace.compute(reading,
      sigma: Keyword.get(cfg, :sigma, 5),
      g_min: Keyword.get(cfg, :g_min, 5),
      g_max: g_max,
      t_d: Keyword.get(cfg, :t_d, 1),
      fallback: g_max
    )
  end

  # Baseline policies (fixed grace, does not look at load) — for comparison in the experiments.
  defp grace_for(:prestop_sleep, _r, cfg, _), do: Keyword.get(cfg, :static_grace, 30)
  defp grace_for(:static30, _r, _cfg, _), do: 30
  defp grace_for(:static300, _r, _cfg, _), do: 300

  # Translates the drain result into a "number of workers lost": the remainder on timeout, or 0 if :ok.
  defp lost({:timeout, remaining}), do: remaining
  defp lost(:ok), do: 0
end
