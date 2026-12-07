defmodule GraceConvergence.Grace do
  @moduledoc """
  Determines **how many seconds of "grace" a pod is granted** before Kubernetes forcibly kills it.

  Some background to understand before reading this module. When Kubernetes deletes a pod (for
  example during a rolling update), it first sends a `SIGTERM` signal to the process, waits for a
  number of seconds called the *termination grace period*, then sends an un-refusable `SIGKILL`.
  If the pod has not finished moving its in-memory state to another node (this process is called
  "handoff") before that deadline, its state is lost. Too short a grace loses state; too long a
  grace makes every deployment slow. The correct value is NOT a constant — it depends on the load
  at that moment.

  This module computes that value from several runtime measurements (collected by
  `GraceConvergence.Probe`). The formula:

      g_star = T_d + B / rho + T_c + sigma     # the time shutdown actually needs
      g      = clamp(g_star, g_min, g_max)     # then kept within sensible bounds

  where
    * `B`     = handoff backlog: how many stateful processes still have to be moved,
    * `rho`   = handoff rate in processes per second (how fast we can move them),
    * `T_c`   = convergence time: how long the cluster needs to "settle" afterwards,
    * `T_d`   = drain time: time to finish in-flight requests before moving state,
    * `sigma` = safety margin, so we are not sitting right on the boundary.

  The key term `B / rho` is just "amount of work / speed = time", i.e. the handoff duration.

  If the measurements do not make sense (for example there is a backlog but no handoff rate has ever
  been observed, so `B / rho` cannot be computed), this function refuses to guess and returns the
  configured *fallback* grace. The fallback is deliberately large: when in doubt, give MORE time,
  not less ("default-safe, not default-fast"), because losing state cannot be undone whereas
  wasting a few seconds can.
  """

  @typedoc """
  A single probe reading: a map with at least the three keys below (extra keys may be present and
  are ignored — that is what `optional(any) => any` means). `backlog` and `rate_eps` are used to
  estimate the handoff duration; `t_c_ms` is the convergence time in milliseconds.
  """
  @type reading :: %{
          optional(any) => any,
          backlog: non_neg_integer(),
          rate_eps: number(),
          t_c_ms: number()
        }

  @doc """
  Computes the grace period, in **whole seconds**, for a single probe `reading`.

  `opts` overrides the policy constants (all in seconds):
    * `:g_min`    – lower bound (default 5): never grant less than this.
    * `:g_max`    – upper bound (default 120): never grant more, so a single misbehaving pod does
                    not hold up the rollout forever.
    * `:sigma`    – safety margin added to the estimate (default 5).
    * `:t_d`      – assumed drain time for in-flight work (default 1).
    * `:fallback` – grace used when the handoff duration cannot be estimated (default `g_max`).
    * `:rate_bias` – factor in (0, 1] applied to the measured rate before it is used (default 1.0).
                    A value below 1 makes the rate estimate conservative (Proposition 1 needs
                    rho_hat <= rho); the coordinator uses 0.5.

  Returns a non-negative integer number of seconds.
  """
  @spec compute(reading, keyword) :: non_neg_integer()
  def compute(reading, opts \\ []) do
    # Read the policy constants from `opts`, falling back to sensible defaults when a key is absent.
    g_min = Keyword.get(opts, :g_min, 5)
    g_max = Keyword.get(opts, :g_max, 120)
    sigma = Keyword.get(opts, :sigma, 5)
    t_d = Keyword.get(opts, :t_d, 1)
    fallback = Keyword.get(opts, :fallback, g_max)
    bias = Keyword.get(opts, :rate_bias, 1.0)

    # The conservative correction scales the rate (not the result), so a backlog of 0 still needs 0 s.
    reading = bias_rate(reading, bias)

    # The core decision. `handoff_seconds/1` returns the estimated handoff duration (B / rho) OR the
    # atom `:unknown` when it cannot be estimated from this reading.
    g =
      case handoff_seconds(reading) do
        # Cannot be estimated -> play it safe with the (large) fallback value.
        :unknown -> fallback
        # Have an estimate -> add drain time, convergence time, and the safety margin.
        secs -> t_d + secs + t_c_seconds(reading) + sigma
      end

    # Clamp to [g_min, g_max] and round to seconds:
    # `max(_, g_min)` raises values that are too small; `min(_, g_max)` caps ones that are too large.
    g |> max(g_min) |> min(g_max) |> round()
  end

  # Multiply a usable rate by the bias; leave unusable readings alone (they take the fallback path).
  defp bias_rate(%{rate_eps: r} = reading, bias)
       when is_number(r) and r > 0 and is_number(bias) and bias > 0,
       do: %{reading | rate_eps: r * bias}

  defp bias_rate(reading, _bias), do: reading

  # --- handoff_seconds/1 : estimate of B / rho, the time to move the entire backlog --------------
  # Elixir tries function clauses top to bottom and uses the FIRST one that matches (pattern + guard),
  # so the order of these three clauses matters.

  # Normal case: backlog `b` (a number) and a positive rate `r` -> time = work / speed = b / r.
  defp handoff_seconds(%{backlog: b, rate_eps: r})
       when is_number(b) and is_number(r) and r > 0,
       do: b / r

  # Nothing to move (backlog is exactly 0) -> handoff takes zero seconds.
  defp handoff_seconds(%{backlog: 0}), do: 0

  # Otherwise (e.g. backlog > 0 but rate is 0 or missing): we cannot compute b / r without dividing
  # by zero or guessing, so report `:unknown` and let `compute/2` use the safe fallback.
  defp handoff_seconds(_), do: :unknown

  # --- t_c_seconds/1 : convert convergence time from milliseconds to seconds ---------------------

  # If `t_c_ms` is present and non-negative, divide by 1000 to convert milliseconds into seconds.
  defp t_c_seconds(%{t_c_ms: ms}) when is_number(ms) and ms >= 0, do: ms / 1000
  # Otherwise treat convergence as negligible (0 seconds).
  defp t_c_seconds(_), do: 0
end
