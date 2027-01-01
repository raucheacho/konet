defmodule KonetWeb.Serializer do
  @moduledoc """
  Phoenix's V2 serializer, with the three things Konet needs on the wire.

    * A message kept in history carries its position in the frame's `ref`, which
      Phoenix leaves null on a broadcast: `[null, "<position>", topic, event,
      payload]`. The payload stays exactly what its sender put in it.
    * A frame over `KONET_MAX_MESSAGE_BYTES` becomes a `konet:oversized` event
      without its content, for the channel to refuse.
    * A text frame leaves as one binary. Phoenix leaves it in pieces, and sending
      a list of pieces to a process copies it: one copy per member of the room.
      A binary is shared by all of them.
  """
  @behaviour Phoenix.Socket.Serializer

  alias Konet.{History, MessageSize}
  alias Phoenix.Socket.{Broadcast, Message, V2}

  @impl true
  def fastlane!(%Broadcast{payload: %History.Message{position: position}} = broadcast) do
    %Broadcast{topic: topic, event: event, payload: payload} = broadcast
    {:socket_push, :text, Jason.encode!([nil, position, topic, event, payload])}
  end

  def fastlane!(broadcast), do: broadcast |> V2.JSONSerializer.fastlane!() |> in_one_piece()

  @impl true
  def encode!(message), do: message |> V2.JSONSerializer.encode!() |> in_one_piece()

  defp in_one_piece({:socket_push, opcode, data}),
    do: {:socket_push, opcode, IO.iodata_to_binary(data)}

  @impl true
  def decode!(raw, opts) do
    message = V2.JSONSerializer.decode!(raw, opts)
    if byte_size(raw) > MessageSize.max_bytes(), do: oversized(message), else: message
  end

  # Phoenix's own events (phx_join, heartbeat) have no channel to refuse them.
  defp oversized(%Message{event: "phx_" <> _} = message), do: message
  defp oversized(%Message{topic: "phoenix"} = message), do: message

  defp oversized(%Message{payload: {:binary, _}} = message),
    do: %{message | event: "konet:oversized", payload: {:binary, ""}}

  defp oversized(%Message{} = message), do: %{message | event: "konet:oversized", payload: %{}}
end
