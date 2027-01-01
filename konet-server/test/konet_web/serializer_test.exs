defmodule KonetWeb.SerializerTest do
  use ExUnit.Case, async: false

  alias Konet.History
  alias KonetWeb.Serializer
  alias Phoenix.Socket.{Broadcast, Message, V1}

  setup do
    Application.put_env(:konet, :max_message_bytes, 100)
    on_exit(fn -> Application.delete_env(:konet, :max_message_bytes) end)
  end

  defp text(frame), do: Serializer.decode!(Jason.encode!(frame), opcode: :text)

  defp decoded({:socket_push, :text, data}),
    do: data |> IO.iodata_to_binary() |> Jason.decode!()

  @kept %Broadcast{
    topic: "room:a",
    event: "m",
    payload: %History.Message{position: "e:7", payload: %{"n" => 1}}
  }

  test "a kept message carries its position in ref, and its payload untouched" do
    assert decoded(Serializer.fastlane!(@kept)) == [nil, "e:7", "room:a", "m", %{"n" => 1}]
  end

  test "a message that is not kept is what Phoenix sends" do
    broadcast = %{@kept | payload: %{"n" => 1}}
    assert decoded(Serializer.fastlane!(broadcast)) == [nil, nil, "room:a", "m", %{"n" => 1}]
  end

  test "a client of the first protocol version gets the payload alone" do
    assert %{"event" => "m", "payload" => %{"n" => 1}} =
             decoded(V1.JSONSerializer.fastlane!(@kept))
  end

  test "an oversized message keeps what it takes to answer it, and nothing else" do
    big = %{"x" => String.duplicate("x", 100)}

    assert %Message{event: "konet:oversized", ref: "2", topic: "room:a", payload: payload} =
             text(["1", "2", "room:a", "broadcast", big])

    assert payload == %{}
    assert %Message{event: "broadcast"} = text(["1", "2", "room:a", "broadcast", %{}])
  end

  test "an oversized binary frame stays binary" do
    frame = <<0, 1, 1, 6, 1, "1", "2", "room:a", "v", 0::size(800)>>

    assert %Message{event: "konet:oversized", ref: "2", payload: {:binary, ""}} =
             Serializer.decode!(frame, opcode: :binary)
  end

  test "Phoenix's own events are never refused" do
    big = %{"x" => String.duplicate("x", 100)}

    assert %Message{event: "phx_join", payload: ^big} =
             text(["1", "1", "room:a", "phx_join", big])

    assert %Message{event: "heartbeat"} = text([nil, "1", "phoenix", "heartbeat", big])
  end
end
