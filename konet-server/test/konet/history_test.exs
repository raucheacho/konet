defmodule Konet.HistoryTest do
  use ExUnit.Case, async: false

  alias Konet.{Broadcast, ChannelRegistry, History}

  setup %{test: test} do
    Application.put_env(:konet, :history_limit, 3)

    on_exit(fn ->
      Application.put_env(:konet, :history_limit, 0)
      Application.delete_env(:konet, :history_ttl_seconds)
    end)

    {:ok, room: "hist-#{:erlang.phash2(test)}-#{System.unique_integer([:positive])}"}
  end

  defp publish(room, events),
    do: Enum.each(events, &Broadcast.publish(room, &1, %{"event" => &1}))

  defp events(%{messages: messages}), do: Enum.map(messages, & &1.event)

  defp sweep do
    for {_, pid, _, _} <- PartitionSupervisor.which_children(History) do
      send(pid, :sweep)
      :sys.get_state(pid)
    end
  end

  test "a newcomer gets the last N messages, oldest first", %{room: room} do
    publish(room, ~w(a b c d e))

    replay = History.replay(room, nil)
    assert events(replay) == ~w(c d e)
    assert [%{payload: %{"event" => "c"}, timestamp: _} | _] = replay.messages
    refute replay.recovered
  end

  test "nothing is kept when the limit is zero", %{room: room} do
    Application.put_env(:konet, :history_limit, 0)
    publish(room, ~w(a))
    assert History.replay(room, nil).messages == []
  end

  describe "recovery" do
    test "gives exactly what followed the position", %{room: room} do
      publish(room, ~w(a b))
      %{position: position} = History.replay(room, nil)
      publish(room, ~w(c d))

      assert %{recovered: true} = replay = History.replay(room, position)
      assert events(replay) == ~w(c d)
      assert %{recovered: true, messages: []} = History.replay(room, replay.position)
    end

    test "works from a room that was still empty", %{room: room} do
      %{position: position, messages: []} = History.replay(room, nil)
      publish(room, ~w(a))
      assert %{recovered: true} = replay = History.replay(room, position)
      assert events(replay) == ~w(a)
    end

    test "says so when more was missed than the buffer holds", %{room: room} do
      %{position: position} = History.replay(room, nil)
      publish(room, ~w(a b c))
      assert %{recovered: true} = History.replay(room, position)
      publish(room, ~w(d))
      assert %{recovered: false} = replay = History.replay(room, position)
      assert events(replay) == ~w(b c d)
    end

    test "a position from another life of the room is unknown", %{room: room} do
      publish(room, ~w(a b))
      %{position: position} = History.replay(room, nil)
      History.forget(room)
      publish(room, ~w(c d))
      assert %{recovered: false} = replay = History.replay(room, position)
      assert events(replay) == ~w(c d)
    end

    test "a forged position is unknown, not a crash", %{room: room} do
      publish(room, ~w(a))
      [epoch, "1"] = String.split(History.replay(room, nil).position, ":")

      for forged <- ["", "x", ":", epoch, "#{epoch}:", "#{epoch}:99", "#{epoch}:-1", 5, %{}, []] do
        assert %{recovered: false} = replay = History.replay(room, forged)
        assert events(replay) == ~w(a)
      end
    end
  end

  test "concurrent senders are delivered in the order of the numbers", %{room: room} do
    Application.put_env(:konet, :history_limit, 1000)
    KonetWeb.Endpoint.subscribe("room:" <> room)

    1..20
    |> Enum.map(fn _ -> Task.async(fn -> publish(room, for(_ <- 1..20, do: "m")) end) end)
    |> Task.await_many()

    numbers =
      for _ <- 1..400 do
        assert_receive %{payload: %History.Message{position: position}}
        position |> String.split(":") |> List.last() |> String.to_integer()
      end

    assert numbers == Enum.to_list(1..400)
  end

  describe "sweep" do
    test "spares a recent room, and one whose members all left", %{room: room} do
      publish(room, ~w(posted-to-nobody))
      sweep()
      assert events(History.replay(room, nil)) == ~w(posted-to-nobody)
    end

    test "drops a room untouched for longer than the TTL", %{room: room} do
      publish(room, ~w(old))
      Application.put_env(:konet, :history_ttl_seconds, 0)
      sweep()
      assert :ets.lookup(:konet_history, room) == []
    end

    test "a quiet room with members loses its messages, not its numbering", %{room: room} do
      publish(room, ~w(a))
      %{position: position} = History.replay(room, nil)
      ChannelRegistry.channel_joined(room)
      :sys.get_state(ChannelRegistry)

      Application.put_env(:konet, :history_ttl_seconds, 0)
      sweep()

      assert %{messages: [], recovered: true} = History.replay(room, position)
      ChannelRegistry.channel_left(room)
    end
  end
end
