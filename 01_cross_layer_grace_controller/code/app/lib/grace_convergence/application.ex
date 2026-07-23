defmodule GraceConvergence.Application do
  @moduledoc """
  **OTP entry point**: the module run when the `:grace_convergence` application starts, and which
  builds its *supervision tree*.

  In OTP, an application starts a single root supervisor that oversees a set of child processes; if
  a child crashes, the supervisor restarts it ("let it crash" then recover automatically). This
  module selects the child list based on the pod's **role**, determined by the `GRACE_ROLE` env:

    * `:operator` -> runs only `GraceConvergence.Operator` (the cross-layer coordinator).
    * `:app` (default) -> runs the stateful workload + probe + adaptive termination hook.

  The same container image is used for both roles; `GRACE_ROLE` is what distinguishes them.
  """
  use Application

  @impl true
  # Called by OTP when the application starts. Assembles the child list per role, then starts the
  # root supervisor with the `:one_for_one` strategy (if one child dies, only that child is restarted).
  def start(_type, _args) do
    cfg = Application.get_all_env(:grace_convergence)

    children =
      case role() do
        # Operator pod: just the cross-layer coordinator (talks to the API server via kubectl).
        :operator ->
          [GraceConvergence.Operator]

        # Application pod (default): stateful workload + probe + adaptive termination.
        :app ->
          cluster_children(cfg) ++
            [
              # Distributed registry (CRDT) for cluster-wide unique worker identity.
              {Horde.Registry, [name: GraceConvergence.Registry, keys: :unique, members: :auto]},
              # Workers are hosted by a LOCAL supervisor (placement is controlled by handoff, not by
              # the Horde ring); Horde.Registry still provides cluster-wide unique identity.
              {DynamicSupervisor, name: GraceConvergence.WorkerSup, strategy: :one_for_one},
              # Phoenix.Tracker-based presence (realistic workload / convergence case study).
              {Phoenix.PubSub, name: GraceConvergence.PubSub},
              GraceConvergence.Presence,
              # Convergence probe (read-only sensor).
              GraceConvergence.Probe,
              # Large shutdown timeout so the adaptive drain has time to run during a graceful stop.
              Supervisor.child_spec({GraceConvergence.Shutdown, []}, shutdown: 310_000)
            ] ++ http_children(cfg)
      end

    Supervisor.start_link(children, strategy: :one_for_one, name: GraceConvergence.Supervisor)
  end

  # Determine the role: from the `GRACE_ROLE` env (set by the operator pod), then from config, default `:app`.
  defp role do
    case System.get_env("GRACE_ROLE") do
      "operator" -> :operator
      _ -> Application.get_env(:grace_convergence, :role, :app)
    end
  end

  # Cluster-formation child (libcluster). Only included when `:start_cluster` is true (disabled in
  # tests so the logic can be tested without actually forming a cluster).
  defp cluster_children(cfg) do
    if Keyword.get(cfg, :start_cluster, true) do
      topologies = Application.get_env(:grace_convergence, :topologies, [])
      [{Cluster.Supervisor, [topologies, [name: GraceConvergence.ClusterSupervisor]]}]
    else
      []
    end
  end

  # HTTP server child (Bandit serves `ProbeHTTP`). Only included when `:start_http` is true
  # (disabled in tests so no port is opened).
  defp http_children(cfg) do
    if Keyword.get(cfg, :start_http, true) do
      [{Bandit, plug: GraceConvergence.ProbeHTTP, port: Keyword.get(cfg, :http_port, 4000)}]
    else
      []
    end
  end
end
