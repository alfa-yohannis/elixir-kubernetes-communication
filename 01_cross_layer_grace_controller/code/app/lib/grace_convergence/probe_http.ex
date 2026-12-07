defmodule GraceConvergence.ProbeHTTP do
  @moduledoc """
  The **HTTP surface** of an application pod. This is how the outside world (the Kubernetes operator
  and the kubelet) talks to the BEAM process inside the pod.

  Built with `Plug.Router` (Plug = Elixir's minimal web library; a "router" maps URL paths to
  code). Three endpoints:
    * `GET  /probe`   — the convergence reading (backlog, rate, T_c) the operator reads to compute
                        grace. Its body is JSON.
    * `GET  /healthz` — the Kubernetes liveness/readiness probe (just "ok" when the pod is healthy).
    * `POST /drain`   — runs the adaptive drain synchronously and only replies after the handoff
                        finishes. Called by the pod's `preStop` hook, so termination *holds back*
                        until the handoff is complete.
  """
  use Plug.Router
  alias GraceConvergence.{Probe, Shutdown}

  # `:match` matches the request against one of the routes below; `:dispatch` runs its code.
  plug(:match)
  plug(:dispatch)

  # Reply with the current probe reading as JSON (Jason = a JSON encoder library).
  get "/probe" do
    send_resp(conn, 200, Jason.encode!(Probe.reading()))
  end

  # Liveness: always reply 200 "ok" as long as this HTTP process is alive.
  get "/healthz" do
    send_resp(conn, 200, "ok")
  end

  # Readiness: 503 once the termination hook has started draining, so the pod stops being advertised
  # as ready even before the EndpointSlice controller marks it terminating.
  get "/readyz" do
    if Shutdown.draining?(),
      do: send_resp(conn, 503, "draining"),
      else: send_resp(conn, 200, "ok")
  end

  # Run the drain and wait for it to finish, then reply with the result (policy, grace, lost) as JSON.
  post "/drain" do
    result = Shutdown.drain_and_await()
    send_resp(conn, 200, Jason.encode!(%{result | result: inspect(result.result)}))
  end

  # Catch-all route: any path that did not match above is answered with 404.
  match _ do
    send_resp(conn, 404, "not found")
  end
end
