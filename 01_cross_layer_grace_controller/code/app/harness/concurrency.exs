# CONCURRENT-UPDATE experiment (review comment 6). Counting the workers left behind at the deadline
# says nothing about updates that arrive WHILE a worker is being moved. Here a separate client node
# sends acknowledged updates (StatefulWorker.incr/2) to every worker during the whole handoff, and we
# compare, per worker, the updates the clients were told had happened with the counter the worker
# holds after the handoff. Two handoff modes:
#   basic    - read state with a call, then stop (the original implementation)
#   quiesced - :sys.suspend, read state, stop (requests that arrive after the suspend are never acked)
# Reported per run: acknowledged updates lost, requests that failed and why, how long each worker was
# unavailable to clients (per worker, from the merged request stream of all clients), workers missing.
#
#   MIX_ENV=test elixir --name cprimary@127.0.0.1 --cookie ck -S mix run harness/concurrency.exs
# Env: CONC_WORKERS (200) CONC_CLIENTS (20) CONC_RATE (50/s) CONC_REPS (5) CONC_THINK_MS (2) CONC_TAG ("").
# Writes data/results_concurrency<TAG>.csv. (Never pkill -f '...@127.0.0.1'.)

Node.set_cookie(:ck)

start_peer = fn name ->
  {:ok, pid, _} =
    :peer.start(%{name: name, host: ~c"127.0.0.1", longnames: true,
                  connection: :standard, args: [~c"-setcookie", ~c"ck"]})
  node = :"#{name}@127.0.0.1"
  :rpc.call(node, :code, :add_paths, [:code.get_path()])
  :rpc.call(node, Application, :put_all_env, [[grace_convergence: Application.get_all_env(:grace_convergence)]])
  {:ok, _} = :rpc.call(node, Application, :ensure_all_started, [:grace_convergence])
  {pid, node}
end

{spid, surv} = start_peer.(:csurv)
{cpid, client} = start_peer.(:cclient)
Process.sleep(2500)
IO.puts("cluster: #{inspect(Node.list())}")

alias GraceConvergence.{Harness, Workers, Handoff, Probe, StatefulWorker, LoadClient}

# workers only ever move to the survivor, never to the client node
Application.put_env(:grace_convergence, :handoff_targets, [surv])

w = String.to_integer(System.get_env("CONC_WORKERS", "200"))
n_clients = String.to_integer(System.get_env("CONC_CLIENTS", "20"))
rate = String.to_integer(System.get_env("CONC_RATE", "50"))
reps = String.to_integer(System.get_env("CONC_REPS", "5"))
think = String.to_integer(System.get_env("CONC_THINK_MS", "2"))
tag = System.get_env("CONC_TAG", "")
modes = [:basic, :quiesced]

wait_until = fn f, tries ->
  Enum.reduce_while(1..tries, false, fn _, _ ->
    if f.(), do: {:halt, true}, else: (Process.sleep(50); {:cont, false})
  end)
end

final_updates = fn id ->
  case :rpc.call(surv, StatefulWorker, :state, [id]) do
    %{updates: u} -> u
    _ -> nil
  end
end

pct = fn [], _ -> 0
         xs, p -> s = Enum.sort(xs); Enum.at(s, min(length(s) - 1, trunc(p * length(s))))
end

run_one = fn mode, rep ->
  Workers.stop_all()
  for n <- Node.list(), do: :rpc.call(n, Workers, :stop_all, [])
  Probe.reset()
  Process.sleep(500)
  Application.put_env(:grace_convergence, :handoff_mode, mode)

  prefix = "c#{mode}#{rep}_"
  ids = for i <- 1..w, do: "#{prefix}#{i}"
  Workers.start_many_local(w, prefix)
  true = wait_until.(fn -> :rpc.call(client, Workers, :count, []) >= w end, 400)

  coord = :rpc.call(client, LoadClient, :start, [ids, n_clients, [timeout_ms: 500, think_ms: think]])
  Process.sleep(1000)

  t0 = System.monotonic_time(:millisecond)
  res = Handoff.drain(120_000, rate)
  drain_ms = System.monotonic_time(:millisecond) - t0
  Process.sleep(1500)
  st = LoadClient.stop(coord)
  Process.sleep(500)

  {lost_acks, applied_unacked, missing} =
    Enum.reduce(ids, {0, 0, 0}, fn id, {la, au, mi} ->
      acked = Map.get(st.acked, id, 0)
      case final_updates.(id) do
        nil -> {la + acked, au, mi + 1}
        f -> {la + max(0, acked - f), au + max(0, f - acked), mi}
      end
    end)

  lows = for {_, {lo, _}} <- st.outages, do: lo
  ups = for {_, {_, up}} <- st.outages, up != nil, do: up
  r = st.fail_reasons
  row = %{mode: mode, rep: rep, workers: w, clients: n_clients, think_ms: think, rate: rate, drain_ms: drain_ms,
          left_behind: (case res do {:timeout, n} -> n; :ok -> 0 end),
          unplaced: Probe.reading().lost,
          requests: st.requests, acked: st.ok, failed: st.failed,
          noproc: Map.get(r, :noproc, 0), shutdown: Map.get(r, :shutdown, 0) + Map.get(r, :normal, 0),
          timeout: Map.get(r, :timeout, 0), other: Map.get(r, :other, 0) + Map.get(r, :nodedown, 0),
          ids_with_failures: map_size(st.outages),
          outage_lo_p50_ms: pct.(lows, 0.5), outage_lo_max_ms: Enum.max(lows, fn -> 0 end),
          outage_up_p50_ms: pct.(ups, 0.5), outage_up_p99_ms: pct.(ups, 0.99),
          outage_up_max_ms: Enum.max(ups, fn -> 0 end),
          unrecovered: st.unrecovered, max_latency_ms: st.max_latency_ms,
          lost_acks: lost_acks, applied_unacked: applied_unacked, workers_missing: missing}
  IO.puts("#{mode} rep=#{rep} drain_ms=#{drain_ms} requests=#{st.requests} failed=#{st.failed} " <>
          "lost_acks=#{lost_acks} applied_unacked=#{applied_unacked} missing=#{missing} " <>
          "outage_ms lo(p50/max)=#{row.outage_lo_p50_ms}/#{row.outage_lo_max_ms} " <>
          "up(p50/p99/max)=#{row.outage_up_p50_ms}/#{row.outage_up_p99_ms}/#{row.outage_up_max_ms} " <>
          "unrecovered=#{st.unrecovered} reasons=#{inspect(r)}")
  row
end

rows = for rep <- 1..reps, mode <- modes, do: run_one.(mode, rep)

data = Path.expand("../../data", File.cwd!())
File.mkdir_p!(data)
cols = [:mode, :rep, :workers, :clients, :think_ms, :rate, :drain_ms, :left_behind, :unplaced, :requests, :acked,
        :failed, :noproc, :shutdown, :timeout, :other, :ids_with_failures, :outage_lo_p50_ms,
        :outage_lo_max_ms, :outage_up_p50_ms, :outage_up_p99_ms, :outage_up_max_ms, :unrecovered, :max_latency_ms, :lost_acks, :applied_unacked, :workers_missing]
File.write!(Path.join(data, "results_concurrency#{tag}.csv"), Harness.csv(rows, cols))

for mode <- modes do
  rs = Enum.filter(rows, &(&1.mode == mode))
  sum = fn k -> Enum.sum(Enum.map(rs, &Map.get(&1, k))) end
  IO.puts("SUMMARY #{mode}: runs=#{length(rs)} requests=#{sum.(:requests)} failed=#{sum.(:failed)} " <>
          "lost_acks=#{sum.(:lost_acks)} missing=#{sum.(:workers_missing)} " <>
          "outage_up_max_ms=#{Enum.max(Enum.map(rs, & &1.outage_up_max_ms))}")
end

:peer.stop(cpid)
:peer.stop(spid)
IO.puts("DONE concurrency")
