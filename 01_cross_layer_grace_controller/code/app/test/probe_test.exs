defmodule GraceConvergence.ProbeTest do
  @moduledoc """
  Tests for `GraceConvergence.Probe` — the "sensor" that feeds the controller. A bug here could
  skew the entire experiment, so we test the rate EWMA, fallback, reset, and edge cases.
  """
  use ExUnit.Case, async: false
  alias GraceConvergence.Probe

  # Probe is a singleton GenServer; clean up its state before each test.
  setup do
    Probe.reset()
    :ok
  end

  test "reading contains the expected keys" do
    r = Probe.reading()
    assert Map.has_key?(r, :backlog)
    assert Map.has_key?(r, :rate_eps)
    assert Map.has_key?(r, :t_c_ms)
  end

  test "before any handoff, the rate falls back to the configured value" do
    old = Application.get_env(:grace_convergence, :handoff_rate_limit)
    Application.put_env(:grace_convergence, :handoff_rate_limit, 500)
    Probe.reset()
    assert Probe.reading().rate_eps == 500.0
    Application.put_env(:grace_convergence, :handoff_rate_limit, old)
  end

  test "EWMA tracks the observed handoff rate" do
    Probe.reset()
    Probe.mark_drain_start()
    # Record 20 handoffs ~10 ms apart -> instantaneous rate ~100/s; the EWMA should converge toward it.
    for _ <- 1..20 do
      Probe.record_handoff(1)
      Process.sleep(10)
    end
    Process.sleep(30)
    rate = Probe.reading().rate_eps
    assert rate > 0
    # Loose bounds (EWMA + scheduling jitter), but it should be in the hundreds, not an extreme value.
    assert rate > 20 and rate < 500
  end

  test "a zero-time-delta handoff does not crash and the rate stays finite" do
    Probe.reset()
    Probe.mark_drain_start()
    # Two handoffs can land in the same millisecond -> must not divide by zero.
    Probe.record_handoff(1)
    Probe.record_handoff(1)
    assert is_number(Probe.reading().rate_eps)
  end

  test "reset clears the handoff history" do
    Probe.mark_drain_start()
    Probe.record_handoff(5)
    Probe.reset()
    assert Probe.reading().handed_off == 0
  end
end
