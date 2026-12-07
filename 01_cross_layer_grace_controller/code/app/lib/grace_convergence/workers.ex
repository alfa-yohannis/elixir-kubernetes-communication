defmodule GraceConvergence.Workers do
  @moduledoc """
  Helpers to **create, count, and find** stateful workers
  (`GraceConvergence.StatefulWorker`).

  There is one subtle but important design decision here. We separate two responsibilities:

    * *Identity* (a cluster-wide unique name) comes from `Horde.Registry`, so any node can find a
      worker by key.
    * *Hosting* (which node actually runs the process) is done by a **local** `DynamicSupervisor` on
      each node — NOT by Horde's distributed supervisor.

  Why not let Horde host it too? Horde would place a restarted process wherever its internal
  hash-ring points, which could be the very node being drained — exactly the node we want to empty.
  By hosting locally and choosing the target node ourselves during handoff, the controller is what
  decides *where* the worker's state lands. (`DynamicSupervisor` is a supervisor for children
  started on demand at runtime, not a fixed list at boot.)

  Some functions use `:rpc.call/4`, Erlang's *remote procedure call*: run a function on another node
  and return its result — this is how we start a worker "over there".
  """
  alias GraceConvergence.StatefulWorker

  @registry GraceConvergence.Registry
  @sup GraceConvergence.WorkerSup

  @doc "Starts a single worker on THIS node's local supervisor, optionally with an initial `state`."
  @spec start_local(term(), term()) :: DynamicSupervisor.on_start_child()
  def start_local(id, state \\ nil) do
    DynamicSupervisor.start_child(@sup, {StatefulWorker, id: id, state: state})
  end

  @doc "Starts a single worker on a given `node` by running `start_local/2` there via RPC."
  def start_on(node, id, state \\ nil) do
    :rpc.call(node, __MODULE__, :start_local, [id, state])
  end

  @doc """
  Starts `n` new workers with keys `"<prefix><i>"`, spread round-robin across every node in the
  cluster (this node plus the peers). `rem(i, length(nodes))` rotates through the node list in turn.
  """
  def start_many(n, prefix \\ "w") when is_integer(n) and n > 0 do
    nodes = [Node.self() | Node.list()]
    Enum.map(1..n, fn i -> start_on(Enum.at(nodes, rem(i, length(nodes))), "#{prefix}#{i}") end)
  end

  @doc """
  Starts `n` new workers all on THIS node. In the drain experiments this is the node that "leaves":
  we pile up the backlog here then measure how well it hands them all off before being killed.
  """
  def start_many_local(n, prefix \\ "w") when is_integer(n) and n > 0 do
    Enum.map(1..n, fn i -> start_local("#{prefix}#{i}") end)
  end

  @doc "Stops every worker hosted on this node (for cleaning up between scenarios)."
  def stop_all do
    # `which_children/1` lists supervisor children as tuples {id, pid, type, modules};
    # we stop each child whose pid is a real process.
    for {_, pid, _, _} <- DynamicSupervisor.which_children(@sup), is_pid(pid) do
      DynamicSupervisor.terminate_child(@sup, pid)
    end

    :ok
  end

  @doc """
  All `{key, pid}` pairs registered across the whole cluster. The argument to
  `Horde.Registry.select/2` is a *match specification* (an Erlang-style pattern-match query):
  `{:"$1", :"$2", :"$3"}` binds key/pid/value, and `[{{:"$1", :"$2"}}]` means "return the {key, pid} pair".
  """
  def all do
    Horde.Registry.select(@registry, [{{:"$1", :"$2", :"$3"}, [], [{{:"$1", :"$2"}}]}])
  end

  @doc """
  The `{key, pid}` pairs whose process is hosted on THIS node **and is still alive**.

  The `Process.alive?/1` check matters because of CRDT timing: when a worker dies, its registry entry
  lingers briefly until its de-registration propagates to all nodes. Without a liveness check, the
  drain loop could keep "finding" that dead entry and loop forever.
  """
  def local do
    Enum.filter(all(), fn {_key, pid} -> node(pid) == Node.self() and Process.alive?(pid) end)
  end

  @doc """
  How many workers are hosted on this node. Uses `DynamicSupervisor.count_children/1`, which is O(1)
  (the supervisor keeps the count), NOT `length(local())`, which sweeps the entire CRDT registry
  every time. This matters because the drain loop calls it repeatedly; the old O(n) version made a
  single drain O(n^2) at large |H|.
  """
  def local_count, do: DynamicSupervisor.count_children(@sup).active

  @doc "How many workers exist across the whole cluster."
  @spec count() :: non_neg_integer()
  def count, do: length(all())

  @doc """
  Selects a surviving node as the handoff target: any connected peer, chosen at random.
  Returns `nil` when this node is isolated (no peers), so there is nowhere to hand off to.
  """
  @spec survivor() :: node() | nil
  def survivor do
    # Optional `:handoff_targets` restricts the choice to the listed nodes that are connected (the
    # experiments use it to keep a client-only node out of the handoff, and to emulate a survivor
    # that becomes unreachable). Unset: any connected peer.
    candidates =
      case Application.get_env(:grace_convergence, :handoff_targets) do
        targets when is_list(targets) -> Enum.filter(targets, &(&1 in Node.list()))
        _ -> Node.list()
      end

    case candidates do
      [] -> nil
      nodes -> Enum.random(nodes)
    end
  end
end
