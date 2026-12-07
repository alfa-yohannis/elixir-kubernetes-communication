# BASELINES experiment (review comments 5 and 8). What does computing the grace per termination buy
# over (a) a fixed grace tuned from history and (b) an application-aware preStop drain that runs until
# the handoff is done under a large cap? And what actually happens when the handoff needs more than
# g_max (120 s)?
#
# History phase: HIST_N loss-free drains of the normal workload (160 workers at 4/s); the tuned fixed
# grace is their longest drain time plus the same margin the policy uses (T_d + sigma = 6 s), rounded
# up, and the measured throughput is the rate the adaptive policy starts from.
#
# Scenarios (handoff throttled to 4/s on the leaving node, one survivor):
#   normal    160 workers               need ~40 s (the paper's heavy load)
#   spike     320 workers               need ~80 s (twice the largest backlog in the history)
#   slowdown  160 workers, rate halves after 20 s            need ~60 s
#   stall     160 workers, survivor unreachable after 20 s   never completes
#   beyond    600 workers               need ~150 s (> g_max)
# Policies:
#   fixed30        Kubernetes default
#   tuned          fixed grace from the history phase (high percentile + margin)
#   adaptive_x1    g = T_d + B/rho + sigma with rho = the history throughput
#   adaptive_x0.5  the same with rho halved (the revised coordinator's estimator)
#   drain300       drain until done, cap 300 s (application-aware preStop drain)
# Each run reports the grace reserved, how long the termination blocked, and the workers lost.
#
#   MIX_ENV=test elixir --name bprimary@127.0.0.1 --cookie ck -S mix run harness/baselines.exs
# Env: BASE_REPS (2) HIST_N (5) BASE_SCENARIOS (comma list). Writes data/results_baselines.csv.

Node.set_cookie(:ck)

{:ok, ppid, _} =
  :peer.start(%{name: :bsurv, host: ~c"127.0.0.1", longnames: true,
                connection: :standard, args: [~c"-setcookie", ~c"ck"]})

surv = :"bsurv@127.0.0.1"
:rpc.call(surv, :code, :add_paths, [:code.get_path()])
:rpc.call(surv, Application, :put_all_env, [[grace_convergence: Application.get_all_env(:grace_convergence)]])
{:ok, _} = :rpc.call(surv, Application, :ensure_all_started, [:grace_convergence])
Process.sleep(2000)

alias GraceConvergence.{Harness, Workers, Handoff, Probe, Grace}

reps = String.to_integer(System.get_env("BASE_REPS", "2"))
hist_n = String.to_integer(System.get_env("HIST_N", "5"))
only = System.get_env("BASE_SCENARIOS", "normal,spike,slowdown,stall,beyond") |> String.split(",")
rate = 4

# One termination: B workers, deadline g seconds (or 300 for drain-until-done), optional mid-drain event.
# Returns {termination_ms, lost, handed_off}.
run = fn b, g_s, event ->
  Application.put_env(:grace_convergence, :handoff_rate_limit, rate)
  Application.put_env(:grace_convergence, :handoff_targets, [surv])
  Workers.stop_all()
  :rpc.call(surv, Workers, :stop_all, [])
  Process.sleep(300)
  Probe.reset()
  Workers.start_many_local(b, "b_")
  Process.sleep(200)

  ev =
    spawn(fn ->
      Process.sleep(20_000)
      case event do
        :slowdown -> Application.put_env(:grace_convergence, :handoff_rate_limit, div(rate, 2))
        :stall -> Application.put_env(:grace_convergence, :handoff_targets, [:"unreachable@127.0.0.1"])
        _ -> :ok
      end
    end)

  t0 = System.monotonic_time(:millisecond)
  res = Handoff.drain(g_s * 1000, :env)
  ms = System.monotonic_time(:millisecond) - t0
  Process.exit(ev, :kill)
  rd = Probe.reading()
  lost = (case res do {:timeout, r} -> r; :ok -> 0 end) + rd.lost
  Application.put_env(:grace_convergence, :handoff_targets, [surv])
  Workers.stop_all()
  {ms, lost, rd.handed_off}
end

# --- history phase ------------------------------------------------------------------------------------
hist = for i <- 1..hist_n do
  {ms, lost, handed} = run.(160, 300, nil)
  IO.puts("history #{i}: drain_ms=#{ms} lost=#{lost}")
  {ms, handed}
end

longest_s = (hist |> Enum.map(&elem(&1, 0)) |> Enum.max()) / 1000
tuned = Float.ceil(longest_s + 1 + 5) |> trunc()
throughput = Enum.sum(Enum.map(hist, fn {ms, h} -> h * 1000 / ms end)) / hist_n
IO.puts("history: longest drain #{longest_s} s -> tuned fixed grace #{tuned} s; throughput #{Float.round(throughput, 3)}/s")

adaptive = fn b, bias ->
  Grace.compute(%{backlog: b, rate_eps: throughput, t_c_ms: 0},
    sigma: 5, g_min: 5, g_max: 120, t_d: 1, fallback: 120, rate_bias: bias)
end

scenarios = [
  {"normal", 160, nil, 40}, {"spike", 320, nil, 80}, {"slowdown", 160, :slowdown, 60},
  {"stall", 160, :stall, :never}, {"beyond", 600, nil, 150}
] |> Enum.filter(fn {n, _, _, _} -> n in only end)

policies = [
  {"fixed30", fn _b -> 30 end},
  {"tuned", fn _b -> tuned end},
  {"adaptive_x1", fn b -> adaptive.(b, 1.0) end},
  {"adaptive_x0.5", fn b -> adaptive.(b, 0.5) end},
  {"drain300", fn _b -> 300 end}
]

rows =
  for rep <- 1..reps, {sc, b, event, need} <- scenarios, {pol, gfun} <- policies do
    g = gfun.(b)
    {ms, lost, handed} = run.(b, g, event)
    IO.puts("#{sc} #{pol} rep=#{rep} grace=#{g} termination_ms=#{ms} lost=#{lost} handed=#{handed}")
    %{scenario: sc, policy: pol, rep: rep, backlog: b, need_s: need, grace_s: g,
      termination_ms: ms, lost: lost, handed_off: handed, tuned_s: tuned,
      hist_throughput: Float.round(throughput, 3)}
  end

data = Path.expand("../../data", File.cwd!())
File.mkdir_p!(data)
File.write!(Path.join(data, "results_baselines.csv"),
  Harness.csv(rows, [:scenario, :policy, :rep, :backlog, :need_s, :grace_s, :termination_ms, :lost,
                     :handed_off, :tuned_s, :hist_throughput]))

:peer.stop(ppid)
IO.puts("DONE baselines")
