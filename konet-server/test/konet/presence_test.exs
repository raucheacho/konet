defmodule Konet.PresenceTest do
  use ExUnit.Case, async: false

  alias Konet.Presence

  # Joins `topic` from a process of its own, which leaves when told to.
  defp connect(topic, user_id) do
    task =
      Task.async(fn ->
        {:ok, ref} = Presence.track(topic, user_id, %{role: "anon"})
        receive do: ({:ready?, from} -> send(from, {:tracked, ref}))
        receive do: (:leave -> ref)
      end)

    send(task.pid, {:ready?, self()})
    assert_receive {:tracked, ref}
    {task, ref}
  end

  setup do
    %{topic: "room:presence-#{System.unique_integer([:positive])}"}
  end

  test "members/1 holds what the tracker lists, for this topic only", %{topic: topic} do
    for user <- ~w(alice alice bob), do: connect(topic, user)
    connect(topic <> "-other", "carol")

    members = Presence.members(topic)
    assert %{"alice" => %{metas: [_, _]}, "bob" => %{metas: [%{role: "anon"}]}} = members
    assert map_size(members) == 2

    listed = for {_user, meta} <- Phoenix.Tracker.list(Presence, topic), do: meta.phx_ref
    read = for {_user, %{metas: metas}} <- members, meta <- metas, do: meta.phx_ref
    assert Enum.sort(read) == Enum.sort(listed)

    assert Presence.members("room:nobody") == %{}
  end

  test "arrivals close together are announced in few diffs, none forgotten", %{topic: topic} do
    KonetWeb.Endpoint.subscribe(topic)
    users = for n <- 1..200, do: "user-#{n}"
    for user <- users, do: connect(topic, user)

    diffs = collect_diffs(MapSet.new(users), [])
    assert length(diffs) < 50
  end

  test "a connection that comes and goes at once is announced both ways", %{topic: topic} do
    KonetWeb.Endpoint.subscribe(topic)
    {task, ref} = connect(topic, "alice")
    send(task.pid, :leave)
    Task.await(task)

    assert ref in announced(:joins) and ref in announced(:leaves)
  end

  defp collect_diffs(missing, diffs) do
    if MapSet.size(missing) == 0 do
      diffs
    else
      assert_receive %{event: "presence_diff", payload: diff}, 1_000
      collect_diffs(MapSet.difference(missing, MapSet.new(Map.keys(diff.joins))), [diff | diffs])
    end
  end

  # The two may fall in one window or in two: look without consuming.
  defp announced(side) do
    Process.sleep(150)
    {:messages, messages} = Process.info(self(), :messages)

    for %{event: "presence_diff", payload: diff} <- messages,
        {_user, %{metas: metas}} <- Map.fetch!(diff, side),
        meta <- metas,
        do: meta.phx_ref
  end
end
