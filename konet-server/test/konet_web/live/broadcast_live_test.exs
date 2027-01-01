defmodule KonetWeb.Studio.BroadcastLiveTest do
  use ExUnit.Case, async: false

  alias KonetWeb.Studio.BroadcastLive

  defp submit(payload, channel \\ "studio-test", event \\ "notice") do
    {:ok, socket} = BroadcastLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
    params = %{"channel" => channel, "event" => event, "payload" => payload}
    {:noreply, socket} = BroadcastLive.handle_event("broadcast", params, socket)
    socket.assigns.result
  end

  test "a JSON object reaches the room" do
    KonetWeb.Endpoint.subscribe("room:studio-test")
    assert {:ok, _} = submit(~s({"text": "hi"}))
    assert_receive %Phoenix.Socket.Broadcast{event: "notice", payload: %{"text" => "hi"}}
  end

  test "anything a member could not send is refused" do
    Application.put_env(:konet, :max_message_bytes, 20)
    on_exit(fn -> Application.delete_env(:konet, :max_message_bytes) end)

    assert {:error, "Channel name" <> _} = submit("{}", " ")
    assert {:error, "This event name" <> _} = submit("{}", "studio-test", "phx_close")
    assert {:error, "The payload must be" <> _} = submit("5")
    assert {:error, "The payload must be" <> _} = submit("{")
    assert {:error, "The payload is over" <> _} = submit(~s({"text": "far too long for it"}))
  end
end
