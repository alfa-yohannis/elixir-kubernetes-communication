defmodule GraceConvergence.StatefulWorker do
  @moduledoc """
  A single **stateful process** — the very unit of work this whole system aims to protect.

  Think of it as a small in-memory object (a chat room, a game session, a user's shopping cart, …):
  it holds state in RAM, and that state MUST NOT be lost when the node hosting it is killed. Before
  the node dies, its state is *handed off* (copied) to a surviving node.

  This is a `GenServer` with `restart: :transient`, meaning the supervisor only restarts it if it
  *crashes* abnormally; a deliberate normal stop (which is what handoff does) is left alone.

  Each worker has a cluster-wide unique name registered in `Horde.Registry`. `Horde.Registry` is a
  *distributed* registry built on a CRDT (Conflict-free Replicated Data Type — a data structure that
  can be modified locally on each node and automatically "merges" to the same result everywhere).
  This registry lets any node look up a worker by key, no matter which node currently hosts it.
  """
  # `restart: :transient` here sets the default restart policy for processes from this module.
  use GenServer, restart: :transient

  @registry GraceConvergence.Registry

  @doc """
  *Child specification*: the "recipe" the supervisor uses to start and manage this process. We
  provide it explicitly so each worker gets a unique supervisor id `{__MODULE__, id}` and a 5-second
  window to stop cleanly. `opts` must contain `:id`.
  """
  def child_spec(opts) do
    id = Keyword.fetch!(opts, :id)

    %{
      id: {__MODULE__, id},
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient,
      shutdown: 5_000
    }
  end

  @doc """
  Starts a single worker process. `opts` must contain `:id` (its unique key) and may contain
  `:state` (the initial state map). The process is registered under its via-tuple so it can be
  reached by key.
  """
  def start_link(opts) do
    id = Keyword.fetch!(opts, :id)
    GenServer.start_link(__MODULE__, opts, name: via(id))
  end

  @doc """
  Builds a *via-tuple* for naming and addressing a worker through `Horde.Registry`. The via-tuple
  `{:via, Registry, {RegistryName, key}}` tells OTP "find this process by `key` in `RegistryName`"
  instead of by a raw PID, so it keeps working even when the worker moves nodes.
  """
  def via(id), do: {:via, Horde.Registry, {@registry, id}}

  @doc "Reads the worker's current state map synchronously, looked up by its `id`."
  def state(id), do: GenServer.call(via(id), :state)

  @doc "Increments the worker's update counter asynchronously (to test/mutate its state)."
  def touch(id), do: GenServer.cast(via(id), :touch)

  @doc """
  Increments the worker's update counter **synchronously** and returns the new value. The reply is
  the acknowledgement a client relies on: an update acknowledged here must survive a handoff. Used
  by the concurrent-update experiment (`harness/concurrency.exs`), which counts acknowledged
  updates per worker and compares them with the counter found after the handoff.
  """
  def incr(id, timeout \\ 1_000), do: GenServer.call(via(id), :incr, timeout)

  # --- GenServer callbacks (run inside the worker process) ---------------------------------------

  @impl true
  # Assemble the worker's initial state. If the caller seeds `:state` (e.g. state received during a
  # handoff), use it; otherwise create a new record stamped with its creation time.
  def init(opts) do
    id = Keyword.fetch!(opts, :id)
    data = Keyword.get(opts, :state) || %{id: id, updates: 0, born: System.os_time(:millisecond)}
    {:ok, data}
  end

  @impl true
  # Answer a :state request with the entire state map (this is what handoff reads before moving it).
  def handle_call(:state, _from, data), do: {:reply, data, data}

  # Acknowledged update: increment the counter and reply with the new value.
  def handle_call(:incr, _from, data) do
    data = Map.update(data, :updates, 1, &(&1 + 1))
    {:reply, data.updates, data}
  end

  @impl true
  # Handle :touch by incrementing the `:updates` counter (starting from 1 if not yet present).
  def handle_cast(:touch, data), do: {:noreply, Map.update(data, :updates, 1, &(&1 + 1))}
end
