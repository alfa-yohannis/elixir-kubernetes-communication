# TWO-MACHINE experiment (review comment 9). The leaving node runs on this machine (A), the survivor
# on a second machine (B) on the same LAN, so every handoff crosses a real network link. Phases:
#   rtt          round-trip time of a distribution call A -> B (200 samples)
#   drains       DRAINS unthrottled drains of BACKLOG workers A -> B (throughput, variance)
#   prospective  PROSP_N terminations per estimator (history_x0.5, ewma_x1); each one gets the grace
#                its estimator gives from earlier terminations, is cut off at that grace, and its
#                left-behind workers are counted lost. From termination HOG_FROM on, background traffic
#                (HOG_BYTES every HOG_MS ms, sent A -> B over the same distribution connection) changes
#                the achievable rate mid-sequence.
#   concurrency  (if CLIENT is set) acknowledged updates from a client node on A during the handoff,
#                basic vs quiesced, CONC_REPS runs each, as in harness/concurrency.exs
#   calib        (only if named in PHASES) one drain without and one with the background traffic, to
#                measure the slowdown it causes on this link before choosing HOG_BYTES and HOG_MS
#
# Start the survivor on B first (same code, same cookie, fixed distribution ports open in the firewall):
#   cd code/app && MIX_ENV=test elixir --name surv@<B_IP> --cookie ck \
#     --erl "-kernel inet_dist_listen_min 9100 inet_dist_listen_max 9105" -S mix run --no-halt
# Optional client node on A (for the concurrency phase), in another terminal:
#   cd code/app && MIX_ENV=test elixir --name cclient@<A_IP> --cookie ck \
#     --erl "-kernel inet_dist_listen_min 9100 inet_dist_listen_max 9105" -S mix run --no-halt
# Then on A:
#   cd code/app && SURV=surv@<B_IP> CLIENT=cclient@<A_IP> MIX_ENV=test elixir --name primary@<A_IP> \
#     --cookie ck --erl "-kernel inet_dist_listen_min 9100 inet_dist_listen_max 9105" \
#     -S mix run harness/twohost.exs
# Writes data/results_twohost_{rtt,drains,prospective,concurrency}.csv.

Node.set_cookie(:ck)
alias GraceConvergence.{Harness, Workers, Handoff, Probe, Grace, StatefulWorker, LoadClient}

surv = String.to_atom(System.fetch_env!("SURV"))
client = case System.get_env("CLIENT") do nil -> nil; c -> String.to_atom(c) end
backlog = String.to_integer(System.get_env("BACKLOG", "6000"))
drains = String.to_integer(System.get_env("DRAINS", "5"))
prosp_n = String.to_integer(System.get_env("PROSP_N", "10"))
hog_from = String.to_integer(System.get_env("HOG_FROM", "6"))
hog_bytes = String.to_integer(System.get_env("HOG_BYTES", "1000000"))
hog_ms = String.to_integer(System.get_env("HOG_MS", "20"))
conc_reps = String.to_integer(System.get_env("CONC_REPS", "5"))
phases = System.get_env("PHASES", "rtt,drains,prospective,concurrency") |> String.split(",")

true = Node.connect(surv)
if client, do: true = Node.connect(client)
Process.sleep(3000)
IO.puts("this node #{Node.self()} on #{elem(:inet.gethostname(), 1)}; peers #{inspect(Node.list())}")
IO.puts("survivor host: #{inspect(:rpc.call(surv, :inet, :gethostname, []))}")
Application.put_env(:grace_convergence, :handoff_targets, [surv])

data = Path.expand("../../data", File.cwd!())
File.mkdir_p!(data)

clean = fn ->
  Workers.stop_all()
  :rpc.call(surv, Workers, :stop_all, [])
  if client, do: :rpc.call(client, Workers, :stop_all, [])
  Process.sleep(500)
end

# --- rtt ----------------------------------------------------------------------------------------------
if "rtt" in phases do
  samples = for _ <- 1..200 do
    {us, _} = :timer.tc(fn -> :rpc.call(surv, :erlang, :node, []) end)
    us
  end
  s = Enum.sort(samples)
  pick = fn p -> Enum.at(s, min(199, trunc(p * 200))) end
  IO.puts("RTT us: p50=#{pick.(0.5)} p90=#{pick.(0.9)} p99=#{pick.(0.99)} max=#{List.last(s)}")
  File.write!(Path.join(data, "results_twohost_rtt.csv"),
    "sample,rtt_us\n" <> Enum.map_join(Enum.with_index(samples, 1), "\n", fn {u, i} -> "#{i},#{u}" end) <> "\n")
end

# One termination with grace g (s) -> %{ms, lost, ewma, thr, started, on_surv, left, unlisted}.
# Every termination starts its workers under new names. Over a network link the registry can still
# list the previous termination's names for a moment after those workers stop, and a worker whose name
# is still listed does not start, which would leave a smaller backlog than intended. `started` records
# how many workers the drain actually began with. Loss is counted end to end: a worker counts as handed
# off only if it runs on the survivor when the drain returns (`on_surv`), so `lost` also covers workers
# that are still on this node (`left`, which a kill at the grace would lose) or that vanished without
# being recorded. `unlisted` counts the workers the handoff found alive here but missing from the
# registry view (see Handoff).
round = :counters.new(1, [])
terminate = fn g ->
  Application.put_env(:grace_convergence, :handoff_rate_limit, nil)
  clean.()
  Probe.reset()
  :counters.add(round, 1, 1)
  Workers.start_many_local(backlog, "t#{:counters.get(round, 1)}_")
  Enum.reduce_while(1..500, nil, fn _, _ ->
    if Workers.local_count() >= backlog, do: {:halt, :ok}, else: (Process.sleep(20); {:cont, nil})
  end)
  started = Workers.local_count()
  if started < backlog, do: IO.puts("WARNING: only #{started} of #{backlog} workers started")
  t0 = System.monotonic_time(:millisecond)
  res = Handoff.drain(g * 1000, nil)
  ms = System.monotonic_time(:millisecond) - t0
  rd = Probe.reading()
  left = Workers.local_count()
  on_surv = :rpc.call(surv, Workers, :local_count, [])
  lost = started - on_surv
  if res == :ok and left > 0, do: IO.puts("WARNING: drain returned :ok with #{left} workers left on this node")
  if lost != left + rd.lost,
    do: IO.puts("WARNING: #{started} started, #{on_surv} on the survivor, #{left} left here, #{rd.lost} recorded lost")
  %{ms: ms, lost: lost, ewma: rd.rate_eps, thr: rd.handed_off * 1000 / max(ms, 1), started: started,
    on_surv: on_surv, left: left, unlisted: rd.unlisted}
end

# --- drains -------------------------------------------------------------------------------------------
if "drains" in phases do
  rows = for i <- 1..drains do
    t = terminate.(600)
    IO.puts("drain #{i}: started=#{t.started} #{t.ms} ms lost=#{t.lost} unlisted=#{t.unlisted} " <>
            "throughput=#{Float.round(t.thr, 1)}/s ewma=#{Float.round(t.ewma, 1)}")
    %{drain: i, backlog: backlog, started: t.started, on_survivor: t.on_surv, drain_ms: t.ms, lost: t.lost,
      unlisted: t.unlisted,
      throughput: Float.round(t.thr, 2), ewma: Float.round(t.ewma, 2)}
  end
  File.write!(Path.join(data, "results_twohost_drains.csv"),
    Harness.csv(rows, [:drain, :backlog, :started, :on_survivor, :drain_ms, :lost, :unlisted, :throughput,
                       :ewma]))
end

# --- calib (only when named in PHASES) ----------------------------------------------------------------
# One drain without and one with the background traffic of the prospective phase, to see how much that
# traffic slows the handoff on this link before choosing HOG_BYTES and HOG_MS. Writes no file.
if "calib" in phases do
  sink = Node.spawn(surv, LoadClient, :sink, [])
  %{ms: ms0, lost: lost0, thr: thr0} = terminate.(600)
  hog = LoadClient.hog(sink, hog_bytes, hog_ms)
  %{ms: ms1, lost: lost1, thr: thr1} = terminate.(600)
  send(hog, :stop)
  Process.sleep(2000)
  Process.exit(sink, :kill)
  IO.puts("calib quiet: #{ms0} ms, #{Float.round(thr0, 1)}/s, lost #{lost0} | traffic #{hog_bytes} B every " <>
          "#{hog_ms} ms: #{ms1} ms, #{Float.round(thr1, 1)}/s, lost #{lost1} | slowdown " <>
          "#{Float.round(ms1 / max(ms0, 1), 2)}x")
end

# --- prospective --------------------------------------------------------------------------------------
if "prospective" in phases do
  sink = Node.spawn(surv, LoadClient, :sink, [])
  grace = fn rate, bias ->
    Grace.compute(%{backlog: backlog, rate_eps: rate, t_c_ms: 0},
      sigma: 5, g_min: 5, g_max: 120, t_d: 1, fallback: 120, rate_bias: bias)
  end

  rows =
    Enum.flat_map([{"history_x0.5", :history, 0.5}, {"ewma_x1", :ewma, 1.0}], fn {name, kind, bias} ->
      %{ewma: ewma0, thr: thr0} = terminate.(600)
      {rows, _, hog} =
        Enum.reduce(1..prosp_n, {[], {ewma0, thr0}, nil}, fn k, {acc, {ewma, thr}, hog} ->
          hog = if k == hog_from, do: LoadClient.hog(sink, hog_bytes, hog_ms), else: hog
          rate = if kind == :ewma, do: ewma, else: thr
          g = grace.(rate, bias)
          t = terminate.(g)
          phase = if k >= hog_from, do: "link_contention", else: "quiet"
          IO.puts("#{name} k=#{k} #{phase} rate_used=#{Float.round(rate * bias, 1)} g=#{g} started=#{t.started} " <>
                  "drain_ms=#{t.ms} lost=#{t.lost} unlisted=#{t.unlisted}")
          {acc ++ [%{estimator: name, k: k, phase: phase, rate_used: Float.round(rate * bias, 2), grace_s: g,
                     started: t.started, on_survivor: t.on_surv, left: t.left, drain_ms: t.ms, lost: t.lost,
                     unlisted: t.unlisted,
                     throughput_after: Float.round(t.thr, 2)}],
           {t.ewma, t.thr}, hog}
        end)
      if hog, do: send(hog, :stop)
      Process.sleep(2000)
      rows
    end)

  Process.exit(sink, :kill)
  File.write!(Path.join(data, "results_twohost_prospective.csv"),
    Harness.csv(rows, [:estimator, :k, :phase, :rate_used, :grace_s, :started, :on_survivor, :left, :drain_ms,
                       :lost, :unlisted, :throughput_after]))
end

# --- concurrency --------------------------------------------------------------------------------------
if "concurrency" in phases and client do
  w = 200
  final = fn id -> case :rpc.call(surv, StatefulWorker, :state, [id]) do %{updates: u} -> u; _ -> nil end end
  pct = fn [], _ -> 0
           xs, p -> s = Enum.sort(xs); Enum.at(s, min(length(s) - 1, trunc(p * length(s)))) end
  rows =
    for rep <- 1..conc_reps, mode <- [:basic, :quiesced] do
      clean.()
      Probe.reset()
      Application.put_env(:grace_convergence, :handoff_mode, mode)
      prefix = "tc#{mode}#{rep}_"
      ids = for i <- 1..w, do: "#{prefix}#{i}"
      Workers.start_many_local(w, prefix)
      Enum.reduce_while(1..400, nil, fn _, _ ->
        if :rpc.call(client, Workers, :count, []) >= w, do: {:halt, :ok}, else: (Process.sleep(50); {:cont, nil})
      end)
      coord = :rpc.call(client, LoadClient, :start, [ids, 20, [timeout_ms: 500, think_ms: 2]])
      Process.sleep(1000)
      t0 = System.monotonic_time(:millisecond)
      Handoff.drain(120_000, 50)
      ms = System.monotonic_time(:millisecond) - t0
      unlisted = Probe.reading().unlisted
      Process.sleep(2000)
      st = LoadClient.stop(coord)
      Process.sleep(500)
      {la, missing} = Enum.reduce(ids, {0, 0}, fn id, {la, mi} ->
        a = Map.get(st.acked, id, 0)
        case final.(id) do nil -> {la + a, mi + 1}; f -> {la + max(0, a - f), mi} end
      end)
      ups = for {_, {_, up}} <- st.outages, up != nil, do: up
      IO.puts("#{mode} rep=#{rep} drain_ms=#{ms} unlisted=#{unlisted} requests=#{st.requests} failed=#{st.failed} lost_acks=#{la} " <>
              "missing=#{missing} outage_up p50/p99/max=#{pct.(ups, 0.5)}/#{pct.(ups, 0.99)}/#{Enum.max(ups, fn -> 0 end)}")
      %{mode: mode, rep: rep, workers: w, drain_ms: ms, unlisted: unlisted, requests: st.requests, failed: st.failed,
        lost_acks: la, workers_missing: missing, outage_up_p50_ms: pct.(ups, 0.5),
        outage_up_p99_ms: pct.(ups, 0.99), outage_up_max_ms: Enum.max(ups, fn -> 0 end),
        unrecovered: st.unrecovered}
    end
  File.write!(Path.join(data, "results_twohost_concurrency.csv"),
    Harness.csv(rows, [:mode, :rep, :workers, :drain_ms, :unlisted, :requests, :failed, :lost_acks, :workers_missing,
                       :outage_up_p50_ms, :outage_up_p99_ms, :outage_up_max_ms, :unrecovered]))
end

clean.()
IO.puts("DONE twohost")
