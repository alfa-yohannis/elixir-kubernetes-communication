defmodule GraceConvergence.LoadClient do
  @moduledoc """
  Client load for the concurrent-update experiment (`harness/concurrency.exs`).

  `start/3` spawns `n` client processes on the local node. Each one loops: pick a worker id at
  random, send it an acknowledged update (`StatefulWorker.incr/2`), and record the outcome. A
  successful reply is an *acknowledged* update: the client was told it happened, so it must still be
  in the worker's counter after any handoff. A failed request (the worker is being moved, or the
  registry still points at the stopped copy) is not acknowledged; the client simply goes on, the way
  a client with retries would.

  `stop/1` stops the clients and returns the merged statistics:
    * `acked`      – map id => number of acknowledged updates
    * `requests`, `ok`, `failed`, `fail_reasons` (reason => count)
    * `outages`    – map id => {lower_ms, upper_ms}: how long that worker was unavailable to the
                     clients, merged over all clients. Lower bound: last failed request minus first
                     failed request. Upper bound: first success after the last failure minus the last
                     success before the first failure. (One client alone revisits an id too rarely to
                     time an outage; the merged request stream samples every id every few ms.)
    * `unrecovered` – ids whose last request failed (still unavailable when the load stopped)
    * `max_latency_ms` – slowest successful request

  Lives in `lib/` (not in the harness script) so that it is loaded on every node of the experiment.
  """
  alias GraceConvergence.StatefulWorker

  @doc "Starts `n` clients over `ids`; options `:timeout_ms` (default 500) and `:think_ms` (default 2)."
  def start(ids, n, opts \\ []) do
    ids = List.to_tuple(ids)
    timeout = Keyword.get(opts, :timeout_ms, 500)
    think = Keyword.get(opts, :think_ms, 2)
    parent = self()

    spawn(fn ->
      clients = for _ <- 1..n, do: spawn_link(fn -> client(ids, timeout, think, fresh()) end)
      send(parent, {:load_started, self()})

      receive do
        {:stop, from} ->
          for c <- clients, do: send(c, {:stop, self()})
          stats = for _ <- clients, do: receive(do: ({:stats, st} -> st))
          send(from, {:load_stats, merge(stats, ids)})
      end
    end)
    |> then(fn coord -> receive(do: ({:load_started, ^coord} -> coord)) end)
  end

  @doc "Stops the clients started by `start/3` and returns their merged statistics."
  def stop(coord) do
    send(coord, {:stop, self()})

    receive do
      {:load_stats, stats} -> stats
    after
      60_000 -> {:error, :no_stats}
    end
  end

  # events: [{index, t_ms, ok?}] newest first
  defp fresh, do: %{acked: %{}, ok: 0, failed: 0, reasons: %{}, events: [], max_lat: 0}

  defp client(ids, timeout, think, st) do
    receive do
      {:stop, coord} -> send(coord, {:stats, st})
    after
      0 ->
        i = :rand.uniform(tuple_size(ids)) - 1
        id = elem(ids, i)
        t0 = System.monotonic_time(:millisecond)

        st =
          try do
            _ = StatefulWorker.incr(id, timeout)
            lat = System.monotonic_time(:millisecond) - t0

            %{st | acked: Map.update(st.acked, id, 1, &(&1 + 1)), ok: st.ok + 1,
                   events: [{i, t0, true} | st.events], max_lat: max(st.max_lat, lat)}
          catch
            :exit, reason ->
              %{st | failed: st.failed + 1,
                     reasons: Map.update(st.reasons, classify(reason), 1, &(&1 + 1)),
                     events: [{i, t0, false} | st.events]}
          end

        if think > 0, do: Process.sleep(think)
        client(ids, timeout, think, st)
    end
  end

  @doc "A process that receives and drops every message (target for `hog/3`)."
  def sink do
    receive do
      _ -> sink()
    end
  end

  @doc """
  Sends `bytes`-sized binaries to `target` every `interval_ms` until told `:stop`: background traffic
  on the same distribution connection the handoff uses (the two-machine experiment's link contention).
  """
  def hog(target, bytes, interval_ms) do
    payload = :binary.copy(<<0>>, bytes)

    spawn(fn -> hog_loop(target, payload, interval_ms) end)
  end

  defp hog_loop(target, payload, interval_ms) do
    receive do
      :stop -> :ok
    after
      interval_ms ->
        send(target, payload)
        hog_loop(target, payload, interval_ms)
    end
  end

  defp classify({:noproc, _}), do: :noproc
  defp classify({:timeout, _}), do: :timeout
  defp classify({:shutdown, _}), do: :shutdown
  defp classify({{:shutdown, _}, _}), do: :shutdown
  defp classify({:normal, _}), do: :normal
  defp classify({{:nodedown, _}, _}), do: :nodedown
  defp classify({:nodedown, _}), do: :nodedown
  defp classify(_), do: :other

  defp merge(stats, ids) do
    base = Enum.reduce(stats, %{acked: %{}, requests: 0, ok: 0, failed: 0, fail_reasons: %{},
                                max_latency_ms: 0}, fn st, acc ->
      %{acc |
        acked: Map.merge(acc.acked, st.acked, fn _, a, b -> a + b end),
        requests: acc.requests + st.ok + st.failed,
        ok: acc.ok + st.ok,
        failed: acc.failed + st.failed,
        fail_reasons: Map.merge(acc.fail_reasons, st.reasons, fn _, a, b -> a + b end),
        max_latency_ms: max(acc.max_latency_ms, st.max_lat)}
    end)

    # per id, the merged request stream sorted by time
    by_id =
      stats
      |> Enum.flat_map(& &1.events)
      |> Enum.group_by(&elem(&1, 0), fn {_, t, ok} -> {t, ok} end)

    {outages, unrecovered} =
      Enum.reduce(by_id, {%{}, 0}, fn {i, evs}, {acc, unrec} ->
        evs = Enum.sort(evs)
        fails = for {t, false} <- evs, do: t

        case fails do
          [] ->
            {acc, unrec}

          _ ->
            first_f = Enum.min(fails)
            last_f = Enum.max(fails)
            before = for {t, true} <- evs, t < first_f, do: t
            after_ = for {t, true} <- evs, t > last_f, do: t
            lower = last_f - first_f
            upper =
              case {before, after_} do
                {_, []} -> nil
                {[], [a | _]} -> a - first_f
                {b, [a | _]} -> a - List.last(b)
              end

            unrec = if after_ == [], do: unrec + 1, else: unrec
            {Map.put(acc, elem(ids, i), {lower, upper}), unrec}
        end
      end)

    Map.merge(base, %{outages: outages, unrecovered: unrecovered})
  end
end
