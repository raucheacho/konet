defmodule Konet.Presence do
  @moduledoc """
  Who is in each room, and the `presence_diff` that tells its members.

  `Phoenix.Presence` announces every arrival on its own. A room that fills up at
  once then costs the square of its size: 1000 members joining together are a
  million frames, which held that room's messages back for seconds and took 2 GB.
  This tracker collects the changes of 50 ms and announces them in one
  `presence_diff` per room, in the format `Phoenix.Presence` uses.
  """
  use Phoenix.Tracker

  alias Phoenix.Tracker.Shard

  @announce_every_ms 50

  def start_link(opts) do
    opts = Keyword.merge([name: __MODULE__, pubsub_server: Konet.PubSub], opts)
    Phoenix.Tracker.start_link(__MODULE__, %{}, opts)
  end

  @doc "Tracks the calling process as a connection of `user_id`, until it exits."
  def track(topic, user_id, meta),
    do: Phoenix.Tracker.track(__MODULE__, self(), topic, user_id, meta)

  @doc """
  Who is on a topic, as `%{user_id => %{metas: [meta]}}`, one meta per connection.

  `Phoenix.Tracker.list/2` asks the tracker for its state, and the answer is a
  copy of the state of *every* topic: with 5000 clients connected, each join
  copied 2 MB and kept it until its process hibernated. This reads the topic's
  rows from the tracker's table instead. The difference between the two is the
  members of a cluster node that went down, and Konet runs on one node.

  Phoenix does not document `dirty_list/2`; `presence_test.exs` holds it to
  `list/2`.
  """
  def members(topic) do
    # One shard, the default: no :pool_size is given above.
    __MODULE__
    |> Shard.name_for_topic(topic, 1)
    |> Shard.dirty_list(topic)
    |> by_user()
  end

  # The state is what is still to announce: %{topic => {joins, leaves}}.
  @impl true
  def init(pending), do: {:ok, pending}

  # A connection that came and went in the same window stays in both lists: a
  # member who joined in between has it in its snapshot, and needs the leave.
  @impl true
  def handle_diff(diff, pending) do
    if pending == %{}, do: Process.send_after(self(), :announce, @announce_every_ms)

    {:ok,
     Map.merge(pending, diff, fn _topic, {joins, leaves}, {new_joins, new_leaves} ->
       {new_joins ++ joins, new_leaves ++ leaves}
     end)}
  end

  @impl true
  def handle_info(:announce, pending) do
    for {topic, {joins, leaves}} <- pending do
      diff = %{joins: by_user(joins), leaves: by_user(leaves)}
      # As Phoenix.Presence does, rather than through the endpoint, which stops
      # before this process does.
      Phoenix.Channel.Server.local_broadcast(Konet.PubSub, topic, "presence_diff", diff)
    end

    {:noreply, %{}}
  end

  defp by_user(connections) do
    connections
    |> Enum.group_by(fn {user_id, _meta} -> user_id end, fn {_user_id, meta} -> meta end)
    |> Map.new(fn {user_id, metas} -> {user_id, %{metas: metas}} end)
  end
end
