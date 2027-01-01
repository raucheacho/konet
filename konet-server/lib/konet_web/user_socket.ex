defmodule KonetWeb.UserSocket do
  use Phoenix.Socket

  channel "room:*", KonetWeb.RoomChannel

  @impl true
  def connect(%{"token" => token}, socket, connect_info) do
    ip = KonetWeb.ClientIP.from_connect_info(connect_info)

    with :ok <- Konet.RateLimiter.check_connection(ip),
         {:ok, claims} <- Konet.Auth.verify(token) do
      socket_id = generate_id()

      # self() is the socket transport process: Konet.Metrics monitors it and
      # decrements when it dies, so the gauge cannot drift.
      Konet.Metrics.connection_opened(self())

      {:ok,
       socket
       |> assign(:user_id, Map.get(claims, "sub", "anon_" <> socket_id))
       |> assign(:role, Map.get(claims, "role", "anon"))
       |> assign(:socket_id, socket_id)
       |> assign(:channels, Map.get(claims, "channels"))
       # fetch, not get: an absent claim leaves sending open, a null one closes it.
       |> assign(:publish, Map.fetch(claims, "publish"))}
    else
      {:error, :rate_limited} -> refuse("rate_limited")
      _ -> refuse("unauthorized")
    end
  end

  def connect(_params, _socket, _connect_info), do: refuse("token_required")

  defp refuse(reason) do
    Konet.Metrics.refused(:connect, reason)
    {:error, %{reason: reason}}
  end

  @impl true
  def id(socket), do: "user_socket:#{socket.assigns.socket_id}"

  defp generate_id,
    do: :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
end
