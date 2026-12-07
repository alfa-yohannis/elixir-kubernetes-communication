defmodule GraceConvergence.RevisionTest do
  @moduledoc """
  Tests for the pieces added in the revision: the conservative rate bias, the coordinator's per-pod
  grace decision, the acknowledged update call, and the quiesced state read.
  """
  use ExUnit.Case, async: false
  alias GraceConvergence.{Grace, Operator, StatefulWorker, Workers}

  @opts [sigma: 5, g_min: 5, g_max: 120, t_d: 1, fallback: 120]

  test "rate_bias scales the rate, so 0.5 doubles the handoff term" do
    r = %{backlog: 100, rate_eps: 10.0, t_c_ms: 0}
    # 1 + 100/10 + 0 + 5 = 16 ; with the rate halved: 1 + 100/5 + 0 + 5 = 26
    assert Grace.compute(r, @opts) == 16
    assert Grace.compute(r, Keyword.put(@opts, :rate_bias, 0.5)) == 26
  end

  test "rate_bias leaves an empty backlog and an unknown rate alone" do
    assert Grace.compute(%{backlog: 0, rate_eps: 0.0, t_c_ms: 0}, Keyword.put(@opts, :rate_bias, 0.5)) == 6
    assert Grace.compute(%{backlog: 50, rate_eps: 0.0, t_c_ms: 0}, Keyword.put(@opts, :rate_bias, 0.5)) == 120
  end

  describe "coordinator decision (history estimator, bias 0.5)" do
    test "an unreachable probe gets g_max" do
      assert {120, "probe_unreachable", nil} = Operator.decide(nil, 10.0)
    end

    test "an empty pod gets the small idle grace" do
      assert {6, "empty", nil} = Operator.decide(%{backlog: 0, rate_eps: 5.0, t_c_ms: 0}, nil)
    end

    test "a backlog with no history gets g_max" do
      assert {120, "no_history", nil} = Operator.decide(%{backlog: 100, rate_eps: 50.0, t_c_ms: 0}, nil)
    end

    test "a backlog with history uses half the measured rate" do
      # history 10/s -> 5/s used: 1 + 100/5 + 0 + 5 = 26
      assert {26, "history", 5.0} = Operator.decide(%{backlog: 100, rate_eps: 50.0, t_c_ms: 0}, 10.0)
    end
  end

  describe "workers" do
    setup do
      Workers.stop_all()
      Process.sleep(50)
      on_exit(fn -> Workers.stop_all() end)
      :ok
    end

    test "incr/1 acknowledges each update with the new counter value" do
      {:ok, _} = Workers.start_local("rv_incr")
      Process.sleep(50)
      assert StatefulWorker.incr("rv_incr") == 1
      assert StatefulWorker.incr("rv_incr") == 2
      assert StatefulWorker.state("rv_incr").updates == 2
    end

    test "a suspended worker still yields its state and does not acknowledge new updates" do
      {:ok, pid} = Workers.start_local("rv_quiesce")
      Process.sleep(50)
      assert StatefulWorker.incr("rv_quiesce") == 1
      :ok = :sys.suspend(pid, 1_000)
      # an update sent while suspended is queued, not acknowledged
      task = Task.async(fn -> catch_exit(StatefulWorker.incr("rv_quiesce", 300)) end)
      assert %{updates: 1} = :sys.get_state(pid, 1_000)
      assert {:timeout, _} = Task.await(task)
      :sys.resume(pid)
    end
  end
end
