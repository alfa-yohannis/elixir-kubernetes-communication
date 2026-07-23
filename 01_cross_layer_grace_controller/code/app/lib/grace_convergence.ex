defmodule GraceConvergence do
  @moduledoc """
  Top-level (facade) module for the grace-convergence controller prototype. It contains only concise
  shortcuts for convenient use from the `iex` console; the real logic lives in other modules:

    * `GraceConvergence.Grace`    — grace period policy (the `g = clamp(...)` formula).
    * `GraceConvergence.Probe`    — convergence probe (reads backlog, rate, T_c).
    * `GraceConvergence.Shutdown` — adaptive termination hook (drains & handoff).
    * `GraceConvergence.Workers`  — creates/counts stateful workers.
  """

  # `defdelegate` creates a function that forwards the call directly to another module (no new logic).

  @doc "Shortcut to `Probe.reading/0`: fetches the current probe reading."
  defdelegate reading(), to: GraceConvergence.Probe

  @doc "Shortcut to `Shutdown.drain_and_await/0`: runs the adaptive drain and waits for it to finish."
  defdelegate drain_and_await(), to: GraceConvergence.Shutdown

  @doc "Shortcut to `Workers.start_many/1`: creates `n` new stateful workers."
  defdelegate start_many(n), to: GraceConvergence.Workers
end
