defmodule GraceConvergence.Presence do
  @moduledoc """
  A **realistic** distributed workload, built on `Phoenix.Tracker` — the CRDT engine underlying
  `Phoenix.Presence` (the Phoenix feature commonly used to track "who is online" across the
  cluster).

  Without needing a web server, we use it to measure the **real membership convergence time** when a
  node leaves: the `T_c` term in the safety invariant. Because this is the genuine Phoenix feature
  (unmodified), the measurement represents a real production workload.

  `use Phoenix.Tracker` provides the required `init/1` and `handle_diff/2` callbacks; the tracker
  propagates presence changes between nodes via `Phoenix.PubSub`.
  """
  use Phoenix.Tracker

  # The name of the PubSub server the tracker uses to propagate changes between nodes.
  @pubsub GraceConvergence.PubSub

  @doc "Starts a tracker shard. `opts` may override `:name`/`:pubsub_server`; defaults to this module."
  def start_link(opts \\ []) do
    opts = Keyword.merge([name: __MODULE__, pubsub_server: @pubsub], opts)
    Phoenix.Tracker.start_link(__MODULE__, opts, opts)
  end

  @impl true
  # The tracker's initial state: simply store the name of the PubSub server in use.
  def init(opts), do: {:ok, %{pubsub_server: Keyword.fetch!(opts, :pubsub_server)}}

  @impl true
  # Called whenever there is a presence change (diff). We do not need to react to anything here,
  # just return the state as-is — all we measure is how long the diff takes to propagate/converge.
  def handle_diff(_diff, state), do: {:ok, state}

  @doc """
  Tracks `key` under `topic`, owned by `pid` (its presence disappears when `pid` dies). This is how
  we add N "presences" from processes on the node that will leave.
  """
  def track(pid, topic, key, meta \\ %{}),
    do: Phoenix.Tracker.track(__MODULE__, pid, topic, key, meta)

  @doc "The number of distinct presences for `topic` cluster-wide, as seen from THIS node."
  def count(topic), do: __MODULE__ |> Phoenix.Tracker.list(topic) |> length()
end
