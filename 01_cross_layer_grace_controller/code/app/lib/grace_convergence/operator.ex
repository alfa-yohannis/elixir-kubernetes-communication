defmodule GraceConvergence.Operator do
  @moduledoc """
  **Cross-layer coordinator**, running as a Kubernetes *operator* pod.

  An "operator" in Kubernetes is a continuously running program that observes the cluster state,
  then adjusts something to match the desired state — a *control loop*. This operator is the bridge
  between two layers: it reads runtime signals from the application (the BEAM layer) then tunes
  Kubernetes behavior (the orchestrator layer).

  On each cycle (`reconcile`) it:
    1. lists all application pods (via `kubectl`),
    2. reads each pod's `/probe` (via HTTP),
    3. computes an adequate grace with `Grace.compute/2` for the worst case (the maximum), then
    4. patches the Deployment's `terminationGracePeriodSeconds`, so the next rollout uses a grace
       that matches the current handoff need.

  It talks to the API server using `kubectl` (run via `System.cmd`) with the pod's ServiceAccount
  (RBAC permissions are in `../../k8s/`). Only runs in the operator role
  (`config :grace_convergence, role: :operator`, set from the env `GRACE_ROLE=operator`).
  """
  use GenServer
  require Logger
  alias GraceConvergence.Grace

  # Interval between reconcile cycles (milliseconds).
  @interval_ms 5_000

  @doc "Starts the operator process and registers it under this module's name."
  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @impl true
  def init(s) do
    # Trigger the first reconcile immediately (sending a message to self); subsequent cycles are
    # scheduled inside the handler.
    send(self(), :reconcile)
    {:ok, s}
  end

  @impl true
  def handle_info(:reconcile, s) do
    # Wrap in try/catch: transient API errors (e.g. network) are only logged, they do NOT crash the
    # operator. This is one of its fail-safe traits — if it cannot reach the API, it stops updating
    # rather than breaking anything.
    try do
      reconcile()
    catch
      kind, e -> Logger.warning("operator reconcile #{inspect(kind)}: #{inspect(e)}")
    end

    # Schedule the next cycle `@interval_ms` ms later (a :reconcile message to self).
    Process.send_after(self(), :reconcile, @interval_ms)
    {:noreply, s}
  end

  @doc "A single reconcile pass: probe all pods -> compute grace -> patch the Deployment."
  @spec reconcile() :: term()
  def reconcile do
    # For each pod IP, fetch its reading; `r = probe(ip)` inside the comprehension also filters out nil
    # (pods that fail to be probed are automatically skipped).
    readings = for ip <- pod_ips(), r = probe(ip), do: r

    if readings != [] do
      # Compute the grace for EACH pod, then take the largest (worst case) for the whole Deployment.
      grace = readings |> Enum.map(&Grace.compute(&1, grace_opts())) |> Enum.max()
      patch_grace(grace)
      Logger.info("operator: pods=#{length(readings)} grace=#{grace}s")
    end
  end

  # Fetch the list of application pod IPs via `kubectl get pods ... -o jsonpath`. Return [] on failure.
  defp pod_ips do
    case System.cmd("kubectl", [
           "get", "pods", "-n", namespace(), "-l", selector(),
           "-o", "jsonpath={.items[*].status.podIP}"
         ]) do
      {out, 0} -> out |> String.split() |> Enum.reject(&(&1 == ""))
      _ -> []
    end
  end

  # Fetch one pod's `/probe` reading over HTTP (`:httpc` = Erlang's built-in HTTP client). Return a
  # compact map {backlog, rate_eps, t_c_ms}, or `nil` if not 200 / on failure.
  defp probe(ip) do
    url = ~c"http://#{ip}:4000/probe"

    case :httpc.request(:get, {url, []}, [{:timeout, 2_000}], []) do
      {:ok, {{_, 200, _}, _, body}} ->
        # Use Jason.decode/1 (not decode!/1): malformed JSON returns {:error, _} rather than crashing.
        # A pod responding invalidly is simply skipped (fail-safe), without taking down the operator.
        case body |> to_string() |> Jason.decode() do
          {:ok, m} -> %{backlog: m["backlog"], rate_eps: m["rate_eps"], t_c_ms: m["t_c_ms"]}
          {:error, _} -> nil
        end

      _ ->
        nil
    end
  end

  # Patch the Deployment's `spec.template.spec.terminationGracePeriodSeconds` field with the `grace`
  # value (a "merge" type JSON patch via `kubectl patch`).
  defp patch_grace(grace) do
    patch = Jason.encode!(%{spec: %{template: %{spec: %{terminationGracePeriodSeconds: grace}}}})

    System.cmd("kubectl", [
      "patch", "deployment", deployment(), "-n", namespace(),
      "--type", "merge", "-p", patch
    ])
  end

  # Gather the policy constants from config to pass to `Grace.compute/2`.
  defp grace_opts do
    cfg = Application.get_all_env(:grace_convergence)
    [sigma: cfg[:sigma], g_min: cfg[:g_min], g_max: cfg[:g_max], t_d: cfg[:t_d], fallback: cfg[:g_max]]
  end

  # Deployment name, namespace, and pod selector — configurable via env, with sensible defaults.
  defp deployment, do: System.get_env("GRACE_DEPLOYMENT", "grace")
  defp namespace, do: System.get_env("GRACE_NAMESPACE", "default")
  defp selector, do: System.get_env("GRACE_SELECTOR", "app=grace")
end
