# PROSPECTIVE ESTIMATOR experiment (review comment 4). Proposition 1 needs a conservative rate
# estimate. Instead of recomputing coverage after the fact, every termination here is granted the grace
# the estimator gives BEFORE it starts, from earlier terminations only, the drain is cut off at that
# grace (as SIGKILL would), and the workers left behind are counted as lost.
#
# One sequence per estimator: a seed drain (not scored), IDLE_N terminations on an idle machine, then
# CPU burners on half the logical cores and CONT_N more terminations. Estimators:
#   ewma_x1      the probe's per-handoff EWMA after the previous drain (the original design)
#   ewma_x0.5    the same, halved (the correction proposed in the first submission)
#   history_x1   the previous termination's whole-drain throughput (handed off / elapsed)
#   history_x0.5 the same, halved (what the revised coordinator uses)
# As in the coordinator, a history estimator does not learn from a termination that was cut off at its
# grace (censored): the next termination gets g_max, and the estimate resumes from the next clean one.
# The first contended termination of each sequence is a regime change: its estimate still comes from
# an idle-machine termination.
#
#   MIX_ENV=test elixir --name pprimary@127.0.0.1 --cookie ck -S mix run harness/prospective.exs
# Env: PROSP_BACKLOG (6000) IDLE_N (3) CONT_N (8) LEAVER_CPUS (0-7) SURV_CPUS (8-15)
# PROSP_OUT (results_prospective.csv). Writes data/$PROSP_OUT.
# Burners are killed by OS pid. (Never pkill -f '...@127.0.0.1'.)

Node.set_cookie(:ck)

{:ok, ppid, _} =
  :peer.start(%{name: :psurv, host: ~c"127.0.0.1", longnames: true,
                connection: :standard, args: [~c"-setcookie", ~c"ck"]})

peer = :"psurv@127.0.0.1"
:rpc.call(peer, :code, :add_paths, [:code.get_path()])
:rpc.call(peer, Application, :put_all_env, [[grace_convergence: Application.get_all_env(:grace_convergence)]])
{:ok, _} = :rpc.call(peer, Application, :ensure_all_started, [:grace_convergence])
Process.sleep(2000)

alias GraceConvergence.{Harness, Workers, Handoff, Probe, Grace}

# Same placement as harness/noisy.exs: leaver and survivor VMs pinned to disjoint core sets
# (LEAVER_CPUS, SURV_CPUS; the defaults suit a 16-thread machine).
leaver_os = System.pid()
surv_os = :rpc.call(peer, System, :pid, [])
{_, 0} = System.cmd("taskset", ["-apc", System.get_env("LEAVER_CPUS", "0-7"), leaver_os])
{_, 0} = System.cmd("taskset", ["-apc", System.get_env("SURV_CPUS", "8-15"), surv_os])

start_burners = fn k ->
  for _ <- 1..k do
    p = Port.open({:spawn, "sh -c 'while :; do :; done'"}, [:binary])
    {:os_pid, os} = Port.info(p, :os_pid)
    {p, os}
  end
end
kill_burners = fn list -> for {_p, os} <- list, do: System.cmd("kill", ["-9", "#{os}"]) end

k_burn = max(1, div(System.schedulers_online(), 2))
b = String.to_integer(System.get_env("PROSP_BACKLOG", "6000"))
idle_n = String.to_integer(System.get_env("IDLE_N", "3"))
cont_n = String.to_integer(System.get_env("CONT_N", "8"))

# One termination with grace `g` seconds -> {drain_ms, lost, ewma_after, throughput}.
terminate = fn g ->
  Application.put_env(:grace_convergence, :handoff_rate_limit, nil)
  Workers.stop_all()
  :rpc.call(peer, Workers, :stop_all, [])
  Process.sleep(300)
  Probe.reset()
  Workers.start_many_local(b, "p_")
  Enum.reduce_while(1..500, nil, fn _, _ ->
    if Workers.local_count() >= b, do: {:halt, :ok}, else: (Process.sleep(20); {:cont, nil})
  end)

  t0 = System.monotonic_time(:millisecond)
  res = Handoff.drain(g * 1000, nil)
  drain_ms = System.monotonic_time(:millisecond) - t0
  rd = Probe.reading()
  lost = (case res do {:timeout, r} -> r; :ok -> 0 end) + rd.lost
  throughput = rd.handed_off * 1000 / max(drain_ms, 1)
  Workers.stop_all()
  {drain_ms, lost, rd.rate_eps, throughput}
end

grace = fn rate, bias ->
  Grace.compute(%{backlog: b, rate_eps: rate, t_c_ms: 0},
    sigma: 5, g_min: 5, g_max: 120, t_d: 1, fallback: 120, rate_bias: bias)
end

estimators = [{"ewma_x1", :ewma, 1.0}, {"ewma_x0.5", :ewma, 0.5},
              {"history_x1", :history, 1.0}, {"history_x0.5", :history, 0.5}]

IO.puts("backlog=#{b} idle_n=#{idle_n} cont_n=#{cont_n} burners=#{k_burn}")

rows =
  Enum.flat_map(estimators, fn {name, kind, bias} ->
    # seed: an unscored idle drain with no practical deadline gives the first estimate
    {_d, _l, ewma0, thr0} = terminate.(600)
    IO.puts("#{name} seed ewma=#{Float.round(ewma0, 1)} throughput=#{Float.round(thr0, 1)}")

    {rows, _, burners} =
      Enum.reduce(1..(idle_n + cont_n), {[], {ewma0, thr0, false}, []}, fn k, {acc, {ewma, thr, censored}, burners} ->
        burners =
          if k == idle_n + 1 do
            bs = start_burners.(k_burn)
            Process.sleep(1500)
            bs
          else
            burners
          end

        phase = if k <= idle_n, do: "idle", else: "contended"
        rate = if kind == :ewma, do: ewma, else: thr
        g = if kind == :history and censored, do: 120, else: grace.(rate, bias)
        {d, lost, ewma2, thr2} = terminate.(g)
        cut = d >= g * 1000 and lost > 0

        IO.puts("#{name} k=#{k} #{phase} rate_used=#{Float.round(rate * bias, 1)} g=#{g} " <>
                "drain_ms=#{d} lost=#{lost} measured_throughput=#{Float.round(thr2, 1)}")

        row = %{estimator: name, k: k, phase: phase, backlog: b, rate_used: Float.round(rate * bias, 2),
                grace_s: g, basis: (if kind == :history and censored, do: "after_censored", else: "estimate"),
                drain_ms: d, lost: lost, covered: lost == 0, cut_off: cut,
                ewma_after: Float.round(ewma2, 2), throughput_after: Float.round(thr2, 2),
                regime_change: k == idle_n + 1}
        {acc ++ [row], {ewma2, thr2, cut}, burners}
      end)

    kill_burners.(burners)
    Process.sleep(3000)
    rows
  end)

data = Path.expand("../../data", File.cwd!())
File.mkdir_p!(data)
File.write!(Path.join(data, System.get_env("PROSP_OUT", "results_prospective.csv")),
  Harness.csv(rows, [:estimator, :k, :phase, :regime_change, :backlog, :rate_used, :basis, :grace_s,
                     :drain_ms, :lost, :covered, :cut_off, :ewma_after, :throughput_after]))

for {name, _, _} <- estimators do
  rs = Enum.filter(rows, &(&1.estimator == name))
  steady = Enum.filter(rs, &(&1.phase == "contended" and not &1.regime_change))
  first = Enum.find(rs, & &1.regime_change)
  IO.puts("SUMMARY #{name}: idle covered #{Enum.count(rs, &(&1.phase == "idle" and &1.covered))}/#{idle_n}, " <>
          "regime-change lost=#{first && first.lost}, contended covered " <>
          "#{Enum.count(steady, & &1.covered)}/#{length(steady)} lost=#{Enum.sum(Enum.map(steady, & &1.lost))} " <>
          "grace=#{inspect(Enum.map(steady, & &1.grace_s), charlists: :as_lists)}")
end

:peer.stop(ppid)
IO.puts("DONE prospective")
