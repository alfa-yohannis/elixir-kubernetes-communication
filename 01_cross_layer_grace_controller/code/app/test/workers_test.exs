defmodule GraceConvergence.WorkersTest do
  @moduledoc """
  Non-cluster tests for `GraceConvergence.Workers`: `survivor/0` when isolated, and the accuracy of
  `local_count/0` (the O(1) version based on `DynamicSupervisor.count_children/1`).
  """
  use ExUnit.Case, async: false
  alias GraceConvergence.Workers

  setup do
    Workers.stop_all()
    Process.sleep(50)
    :ok
  end

  test "survivor/0 returns nil when there is no peer (isolated node)" do
    # In the test environment there is no cluster, so Node.list() is empty.
    assert Workers.survivor() == nil
  end

  test "local_count/0 starts at 0 and tracks workers started/stopped" do
    assert Workers.local_count() == 0

    Workers.start_local("wt_a")
    Workers.start_local("wt_b")
    Process.sleep(80)
    assert Workers.local_count() == 2

    Workers.stop_all()
    Process.sleep(80)
    assert Workers.local_count() == 0
  end
end
