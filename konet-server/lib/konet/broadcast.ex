defmodule Konet.Broadcast do
  @moduledoc """
  The one way a JSON message reaches a room, whoever sends it: a member, the
  HTTP API or the Studio. It counts the message, numbers and keeps it when
  history is on, and fans it out.

  Binary frames do not come through here: see `KonetWeb.RoomChannel`.
  """

  alias Konet.{History, Metrics}

  # Names the server or the SDKs give their own events. An SDK cannot tell a
  # member's "phx_close" or "konet:floor" from the server's, so nobody else may
  # send one.
  @reserved ~w(presence presence_state presence_diff send_error binary_error)

  @doc "Whether an application may use this event name."
  def check_event("phx_" <> _), do: {:error, :reserved_event}
  def check_event("konet:" <> _), do: {:error, :reserved_event}
  def check_event(event) when event in @reserved, do: {:error, :reserved_event}
  def check_event(event) when is_binary(event), do: :ok

  @doc "Sends to a room. The caller has passed the name through `check_event/1`."
  def publish(room_id, event, payload) when is_binary(event) and is_map(payload) do
    Metrics.message_sent()

    if History.enabled?() do
      History.record(room_id, event, payload, &deliver(room_id, event, &1))
    else
      deliver(room_id, event, payload)
    end
  end

  defp deliver(room_id, event, payload),
    do: KonetWeb.Endpoint.broadcast!("room:" <> room_id, event, payload)
end
