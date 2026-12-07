# NOISY-LOAD experiment (robustness to a non-sterile machine). The throttled table runs are
# deterministic (drain 95% CI +-0.005 s), which can look "too clean" to a reviewer. Here we run the
# ADAPTIVE controller UNTHROTTLED, first on an idle machine and then under real background CPU
# contention (busy-loop burners on ~half the logical cores), and show that: (a) no state is lost in
# either phase, (b) the granted grace still covers the drain, and (c) the drain time now carries real,
# measurable variance driven by contention, while the EWMA rate estimate stays sane.
#   MIX_ENV=test elixir --name primary@127.0.0.1 --cookie ck -S mix run harness/noisy.exs
# Writes data/results_noisy.csv. (Never pkill -f '...@127.0.0.1' -- it kills this shell; burners are
# killed by explicit PID below.)

Node.set_cookie(:ck)

{:ok, ppid, _peer} =
  :peer.start(%{name: :surv, host: ~c"127.0.0.1", longnames: true,
                connection: :standard, args: [~c"-setcookie", ~c"ck"]})

peer = :"surv@127.0.0.1"
:rpc.call(peer, :code, :add_paths, [:code.get_path()])
:rpc.call(peer, Application, :put_all_env, [[grace_convergence: Application.get_all_env(:grace_convergence)]])
{:ok, _} = :rpc.call(peer, Application, :ensure_all_started, [:grace_convergence])
Process.sleep(2000)

alias GraceConvergence.{Harness, Workers, Handoff, Probe, Grace}

# --- Careful-emulation hardening (P5): pin the leaver and survivor VMs (ALL threads, -a) to
#     DISJOINT physical core sets, so neither node can steal the other's CPU. Still one host
#     (shared L3 / memory bandwidth / thermal budget), so the paper keeps calling it an emulation.
#     LEAVER_CPUS and SURV_CPUS override the core sets (the defaults suit a 16-thread machine).
leaver_cpus = System.get_env("LEAVER_CPUS", "0-7")
surv_cpus = System.get_env("SURV_CPUS", "8-15")
leaver_os = System.pid()
surv_os = :rpc.call(peer, System, :pid, [])
{_, 0} = System.cmd("taskset", ["-apc", leaver_cpus, leaver_os])
{_, 0} = System.cmd("taskset", ["-apc", surv_cpus, surv_os])
IO.puts("pinned (all threads): leaver(#{leaver_os})->cores #{leaver_cpus}, survivor(#{surv_os})->cores #{surv_cpus}")

# --- CPU-contention burners: busy loops on ~half the logical cores (a portable stand-in for
#     `stress-ng --cpu`). Tracked by OS pid and killed explicitly at the end. ---
start_burners = fn k ->
  for _ <- 1..k do
    p = Port.open({:spawn, "sh -c 'while :; do :; done'"}, [:binary])
    {:os_pid, os} = Port.info(p, :os_pid)
    {p, os}
  end
end
kill_burners = fn list -> for {_p, os} <- list, do: System.cmd("kill", ["-9", "#{os}"]) end

cores = System.schedulers_online()
k = max(1, div(cores, 2))
backlog = 6000
reps = 8

# One unthrottled adaptive drain of `backlog` workers -> {drain_ms, lost, measured_rate, grace_next}.
one_drain = fn b ->
  Application.put_env(:grace_convergence, :grace_policy, :m3)
  Application.put_env(:grace_convergence, :handoff_rate_limit, nil)
  Probe.reset()
  Workers.stop_all()
  for n <- Node.list(), do: :rpc.call(n, Workers, :stop_all, [])
  Process.sleep(200)

  Workers.start_many_local(b, "noisy_")
  Enum.reduce_while(1..200, nil, fn _, _ ->
    if Workers.local_count() >= b, do: {:halt, :ok}, else: (Process.sleep(20); {:cont, nil})
  end)

  t0 = System.monotonic_time(:millisecond)
  res = Handoff.drain(120_000, nil)
  drain_ms = System.monotonic_time(:millisecond) - t0
  lost = case res do {:timeout, r} -> r; :ok -> 0 end

  # Rate the probe now reports (EWMA of the just-observed, possibly contended, handoffs) and the grace
  # the NEXT termination would be granted from it -- must stay >= the drain we just measured.
  rate = Probe.reading().rate_eps
  gnext = Grace.compute(%{backlog: b, rate_eps: rate, t_c_ms: 0},
            sigma: 5, g_min: 5, g_max: 120, t_d: 1, fallback: 120)
  Workers.stop_all()
  {drain_ms, lost, rate, gnext}
end

run_phase = fn label ->
  for r <- 1..reps do
    {d, l, rate, g} = one_drain.(backlog)
    IO.puts("#{label} rep=#{r} drain_ms=#{d} lost=#{l} rate=#{Float.round(rate, 1)} grace_next=#{g}")
    %{phase: label, rep: r, drain_ms: d, lost: l, rate_eps: Float.round(rate, 2), grace_next: g}
  end
end

IO.puts("cores=#{cores} burners=#{k} backlog=#{backlog} reps=#{reps}")

# Phase 1: sterile (idle machine).
sterile = run_phase.("sterile")

# Phase 2: under CPU contention.
bs = start_burners.(k)
IO.puts("started #{k} CPU burners")
Process.sleep(1500)
contended = run_phase.("contended")
kill_burners.(bs)
IO.puts("killed burners")

rows = sterile ++ contended
data = Path.expand("../../data", File.cwd!())
File.mkdir_p!(data)
File.write!(Path.join(data, "results_noisy.csv"),
  Harness.csv(rows, [:phase, :rep, :drain_ms, :lost, :rate_eps, :grace_next]))

summ = fn rs ->
  ds = Enum.map(rs, & &1.drain_ms)
  n = length(ds); mean = Enum.sum(ds) / n
  sd = :math.sqrt(Enum.reduce(ds, 0.0, fn x, a -> a + (x - mean) * (x - mean) end) / n)
  ci = 1.96 * sd / :math.sqrt(n)
  lost = Enum.sum(Enum.map(rs, & &1.lost))
  rates = Enum.map(rs, & &1.rate_eps)
  %{mean_ms: Float.round(mean, 1), ci95_ms: Float.round(ci, 1),
    min_ms: Enum.min(ds), max_ms: Enum.max(ds), total_lost: lost,
    rate_mean: Float.round(Enum.sum(rates) / n, 1)}
end

IO.inspect(summ.(sterile), label: "STERILE")
IO.inspect(summ.(contended), label: "CONTENDED")

:peer.stop(ppid)
IO.puts("DONE noisy")
