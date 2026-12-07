defmodule GraceConvergence.Operator do
  @moduledoc """
  **Cross-layer coordinator**, running as a Kubernetes pod (`GRACE_ROLE=operator`).

  The coordinator owns the terminations of the application pods. The application runs as a
  StatefulSet with `updateStrategy: OnDelete`, so a template change (a new image, say) does not by
  itself delete any pod. On every tick the coordinator:

    1. reads the StatefulSet and its pods through the API server (`kubectl`);
    2. picks the next pod that has to go: an outdated pod (its `controller-revision-hash` differs from
       the StatefulSet's `updateRevision`) or a pod a drain asked for (annotation
       `grace.io/evict=requested`, set by `k8s/grace-drain.sh`), highest ordinal first;
    3. only if no termination is in flight and every replica is Ready: reads that pod's `/probe`,
       computes the pod's own grace `g` with `Grace.compute/2`, and terminates it with that grace,
       through the Eviction API with `deleteOptions.gracePeriodSeconds = g` (default) or a DELETE with
       `gracePeriodSeconds = g`. The API server records `g` as the pod's
       `metadata.deletionGracePeriodSeconds`, and the kubelet enforces it: it runs the preStop hook
       (which drains the node), sends SIGTERM when the hook returns, and SIGKILL at `g` (+2 s if the
       hook is still running);
    4. waits until the pod object is gone and its replacement is Ready, then moves on.

  The coordinator never edits the pod template. The template's `terminationGracePeriodSeconds` stays
  at `g_max` and only governs terminations the coordinator did not start (a plain `kubectl drain`, a
  manual delete, a soft node-pressure eviction up to the kubelet's `evictionMaxPodGracePeriod`), where
  the preStop hook still drains until done. A hard node-pressure eviction gives no grace at all.

  Completion is read from the API server (the pod object disappearing), not from the departing pod,
  so a pod or probe that stops answering cannot stall the rollout beyond its own grace. A probe that
  cannot be read at decision time yields `g = g_max`.

  Rate estimate (`GRACE_RATE_SOURCE`):
    * `history` (default) — the end-to-end throughput of the previous coordinated termination with a
      non-trivial backlog, `B_k / (t_gone - t_delete)`, multiplied by `GRACE_RATE_BIAS` (default 0.5).
      It is measured after the fact on real terminations, includes every fixed cost of a termination,
      and is used only for later terminations. With no history yet the pod gets `g_max`.
    * `probe` — the pod's own EWMA rate from `/probe`, multiplied by the same bias.

  Each step is logged as one `COORD event=...` line with wall-clock milliseconds; the `decide` line
  also carries `g_max_all`, the largest grace any pod would need at that moment, which is what a single
  workload-wide value would have to be.

  Environment: `GRACE_STATEFULSET` (default `grace`), `GRACE_NAMESPACE` (`default`),
  `GRACE_SELECTOR` (`app=grace`), `GRACE_RATE_SOURCE`, `GRACE_RATE_BIAS`, `GRACE_ACTUATION`
  (`evict` | `delete`), `GRACE_TICK_MS` (1000), `GRACE_MIN_HIST_BACKLOG` (20).
  """
  use GenServer
  require Logger
  alias GraceConvergence.Grace

  @doc "Starts the coordinator process and registers it under this module's name."
  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @impl true
  def init(_) do
    send(self(), :tick)
    Logger.info("COORD event=start t_ms=#{wall_ms()} workload=statefulset/#{workload()} " <>
                  "rate_source=#{rate_source()} bias=#{bias()} actuation=#{actuation()}")
    {:ok, %{inflight: nil, history: nil}}
  end

  @impl true
  def handle_info(:tick, s) do
    # Transient API or probe errors are logged and the tick is skipped: nothing is terminated
    # unless the coordinator has a complete, fresh view.
    s =
      try do
        step(s)
      catch
        kind, e ->
          Logger.warning("COORD event=error kind=#{inspect(kind)} error=#{inspect(e)}")
          s
      end

    Process.send_after(self(), :tick, tick_ms())
    {:noreply, s}
  end

  @doc "One coordination step on state `s` (exposed for tests)."
  def step(s) do
    with {:ok, sts} <- kget(["statefulset", workload()]),
         {:ok, list} <- kget(["pods", "-l", selector()]) do
      pods = Enum.map(list["items"] || [], &pod_view/1)
      update_rev = get_in(sts, ["status", "updateRevision"])
      replicas = get_in(sts, ["spec", "replicas"]) || 0

      s
      |> track_inflight(pods, replicas)
      |> maybe_start_next(pods, update_rev, replicas)
    else
      _ -> s
    end
  end

  # --- termination in flight ------------------------------------------------------------------------

  defp track_inflight(%{inflight: nil} = s, _pods, _replicas), do: s

  defp track_inflight(%{inflight: %{phase: :terminating} = f} = s, pods, _replicas) do
    if Enum.any?(pods, &(&1.uid == f.uid)) do
      s
    else
      # The pod object is gone: the kubelet has stopped the container (handoff complete, or killed
      # at its grace). The elapsed time gives the end-to-end throughput of this termination.
      now = mono_ms()
      dur = now - f.t_delete
      # A pod still there when its grace ran out was killed (or exited in the kubelet's 2 s
      # extension): part of its backlog may never have moved, so B/elapsed is not a throughput.
      # Such a sample is censored; the next termination falls back to g_max until a clean one exists.
      censored = dur >= f.g * 1000
      measured = if not censored and f.backlog >= min_hist_backlog() and dur > 0, do: f.backlog * 1000 / dur
      history = cond do
        censored -> nil
        measured -> measured
        true -> s.history
      end

      Logger.info("COORD event=gone pod=#{f.name} uid=#{short(f.uid)} t_ms=#{wall_ms()} " <>
                    "elapsed_ms=#{dur} backlog=#{f.backlog} g=#{f.g} censored=#{censored} " <>
                    "measured_rate=#{fmt(measured)}")

      %{s | inflight: Map.merge(f, %{phase: :replacing, t_gone: now}), history: history}
    end
  end

  defp track_inflight(%{inflight: %{phase: :replacing} = f} = s, pods, replicas) do
    if all_ready?(pods, replicas) do
      now = mono_ms()
      Logger.info("COORD event=ready pod=#{f.name} t_ms=#{wall_ms()} " <>
                    "replace_ms=#{now - f.t_gone} total_ms=#{now - f.t_delete}")
      %{s | inflight: nil}
    else
      s
    end
  end

  # --- choosing and terminating the next pod ---------------------------------------------------------

  defp maybe_start_next(%{inflight: nil} = s, pods, update_rev, replicas) do
    candidates =
      pods
      |> Enum.filter(&(not &1.deleting and (&1.evict or (update_rev != nil and &1.rev != update_rev))))
      |> Enum.sort_by(&ordinal/1, :desc)

    cond do
      candidates == [] -> s
      not all_ready?(pods, replicas) -> s
      true -> terminate(s, hd(candidates), pods)
    end
  end

  defp maybe_start_next(s, _pods, _update_rev, _replicas), do: s

  defp terminate(s, pod, pods) do
    reading = probe(pod.ip)
    {g, basis, rate_used} = decide(reading, s.history)

    # What one workload-wide value would have to be right now: the largest per-pod need.
    g_all =
      pods
      |> Enum.reject(& &1.deleting)
      |> Enum.map(fn p -> p |> Map.get(:ip) |> probe() |> decide(s.history) |> elem(0) end)
      |> Enum.max(fn -> g end)

    backlog = if reading, do: reading.backlog, else: -1

    Logger.info("COORD event=decide pod=#{pod.name} uid=#{short(pod.uid)} t_ms=#{wall_ms()} " <>
                  "backlog=#{backlog} basis=#{basis} rate_hist=#{fmt(s.history)} " <>
                  "rate_used=#{fmt(rate_used)} g=#{g} g_max_all=#{g_all} reason=#{reason(pod)}")

    case actuate(actuation(), pod.name, g) do
      :ok ->
        Logger.info("COORD event=#{actuation()} pod=#{pod.name} t_ms=#{wall_ms()} grace=#{g}")

        %{s | inflight: %{name: pod.name, uid: pod.uid, backlog: max(backlog, 0), g: g,
                         t_delete: mono_ms(), phase: :terminating}}

      {:error, out} ->
        Logger.warning("COORD event=#{actuation()}_failed pod=#{pod.name} out=#{inspect(out)}")
        s
    end
  end

  @doc """
  The grace for one pod: `{g, basis, rate_used}`. A probe that cannot be read, or a backlog with no
  usable rate, gets `g_max`.
  """
  def decide(nil, _history), do: {g_max(), "probe_unreachable", nil}

  def decide(%{backlog: 0} = r, _history),
    do: {Grace.compute(%{r | rate_eps: 1.0}, grace_opts()), "empty", nil}

  def decide(r, history) do
    rate =
      case rate_source() do
        "probe" -> r.rate_eps
        _ -> history
      end

    if is_number(rate) and rate > 0 do
      used = rate * bias()
      {Grace.compute(%{r | rate_eps: used}, grace_opts()), rate_source(), used}
    else
      {g_max(), "no_history", nil}
    end
  end

  # Eviction (respects PodDisruptionBudgets) or plain DELETE, both carrying gracePeriodSeconds = g.
  defp actuate("delete", name, g) do
    case System.cmd("kubectl", ["delete", "pod", name, "-n", ns(), "--grace-period=#{g}", "--wait=false"],
           stderr_to_stdout: true) do
      {_, 0} -> :ok
      {out, _} -> {:error, out}
    end
  end

  defp actuate(_evict, name, g) do
    body = %{apiVersion: "policy/v1", kind: "Eviction",
             metadata: %{name: name, namespace: ns()},
             deleteOptions: %{gracePeriodSeconds: g}}

    file = Path.join(System.tmp_dir!(), "evict-#{name}.json")
    File.write!(file, Jason.encode!(body))

    case System.cmd("kubectl", ["create", "--raw", "/api/v1/namespaces/#{ns()}/pods/#{name}/eviction",
                                "-f", file], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {out, _} -> {:error, out}
    end
  end

  # --- reading the cluster ----------------------------------------------------------------------------

  defp kget(args) do
    case System.cmd("kubectl", ["get" | args] ++ ["-n", ns(), "-o", "json"], stderr_to_stdout: true) do
      {out, 0} -> Jason.decode(out)
      {out, _} -> {:error, out}
    end
  end

  defp pod_view(p) do
    md = p["metadata"] || %{}
    st = p["status"] || %{}

    %{name: md["name"], uid: md["uid"],
      rev: get_in(md, ["labels", "controller-revision-hash"]),
      ip: st["podIP"],
      deleting: md["deletionTimestamp"] != nil,
      evict: get_in(md, ["annotations", "grace.io/evict"]) == "requested",
      ready: Enum.any?(st["conditions"] || [], &(&1["type"] == "Ready" and &1["status"] == "True"))}
  end

  defp all_ready?(pods, replicas),
    do: Enum.count(pods, &(&1.ready and not &1.deleting)) >= replicas and
          not Enum.any?(pods, & &1.deleting)

  defp reason(%{evict: true}), do: "drain_request"
  defp reason(_), do: "outdated_revision"

  defp ordinal(%{name: name}) do
    case Integer.parse(name |> String.split("-") |> List.last()) do
      {n, ""} -> n
      _ -> -1
    end
  end

  # One pod's `/probe` reading, or `nil` if the pod has no IP, does not answer, or answers garbage.
  defp probe(nil), do: nil

  defp probe(ip) do
    case :httpc.request(:get, {~c"http://#{ip}:4000/probe", []}, [{:timeout, 2_000}], []) do
      {:ok, {{_, 200, _}, _, body}} ->
        case body |> to_string() |> Jason.decode() do
          {:ok, %{"backlog" => b} = m} when is_integer(b) and b >= 0 ->
            %{backlog: b, rate_eps: m["rate_eps"], t_c_ms: m["t_c_ms"]}

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  # --- configuration ----------------------------------------------------------------------------------

  defp grace_opts do
    cfg = Application.get_all_env(:grace_convergence)
    [sigma: cfg[:sigma] || 5, g_min: cfg[:g_min] || 5, g_max: g_max(), t_d: cfg[:t_d] || 1,
     fallback: g_max()]
  end

  defp g_max, do: Application.get_env(:grace_convergence, :g_max, 120)
  defp workload, do: System.get_env("GRACE_STATEFULSET", "grace")
  defp ns, do: System.get_env("GRACE_NAMESPACE", "default")
  defp selector, do: System.get_env("GRACE_SELECTOR", "app=grace")
  defp rate_source, do: System.get_env("GRACE_RATE_SOURCE", "history")
  defp actuation, do: System.get_env("GRACE_ACTUATION", "evict")
  defp tick_ms, do: env_num("GRACE_TICK_MS", 1000)
  defp min_hist_backlog, do: env_num("GRACE_MIN_HIST_BACKLOG", 20)
  defp bias, do: env_num("GRACE_RATE_BIAS", 0.5)

  defp env_num(key, default) do
    case System.get_env(key) do
      nil -> default
      v -> case Float.parse(v) do
             {f, _} -> if is_integer(default), do: round(f), else: f
             :error -> default
           end
    end
  end

  defp fmt(nil), do: "none"
  defp fmt(x) when is_float(x), do: :erlang.float_to_binary(x, decimals: 2)
  defp fmt(x), do: to_string(x)
  defp short(uid) when is_binary(uid), do: String.slice(uid, 0, 8)
  defp short(_), do: "-"
  defp wall_ms, do: System.os_time(:millisecond)
  defp mono_ms, do: System.monotonic_time(:millisecond)
end
