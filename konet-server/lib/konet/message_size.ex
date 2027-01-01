defmodule Konet.MessageSize do
  @moduledoc """
  The ceiling on one message, `KONET_MAX_MESSAGE_BYTES`.

  A frame over it is refused with `message_too_large` by
  `KonetWeb.Serializer` and `KonetWeb.RoomChannel`, and the connection stays
  open. To answer, the server has to read the frame first, so a second, harder
  limit closes the connection of a client that goes far beyond: Bandit's
  `max_frame_size`, set to four times this in `config/runtime.exs`.
  """

  @default_bytes 262_144

  def max_bytes, do: Application.get_env(:konet, :max_message_bytes, @default_bytes)

  @doc "Whether a payload that did not arrive in a frame, from the HTTP API or the Studio, is over."
  def too_large?(payload),
    do: payload |> Jason.encode_to_iodata!() |> IO.iodata_length() > max_bytes()
end
