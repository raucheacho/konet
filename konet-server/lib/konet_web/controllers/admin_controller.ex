defmodule KonetWeb.AdminController do
  use KonetWeb, :controller
  alias Konet.{Auth, Presence, Metrics, ChannelRegistry}

  def root(conn, _params) do
    json(conn, %{
      name: "Konet",
      version: Konet.Version.current(),
      status: "running",
      studio: "/studio"
    })
  end

  def health(conn, _params) do
    m = Metrics.get()

    json(conn, %{
      status: "ok",
      version: Konet.Version.current(),
      connections: m.connections,
      uptime_seconds: DateTime.diff(DateTime.utc_now(), m.started_at, :second)
    })
  end

  def channels(conn, _params) do
    case require_service_key(conn) do
      {:ok, _claims} -> json(conn, %{channels: ChannelRegistry.list()})
      {:halt, conn} -> conn
    end
  end

  def presence(conn, %{"channel" => channel}) do
    case require_service_key(conn) do
      {:ok, _claims} ->
        presence =
          Presence.list("room:#{channel}")
          |> Enum.map(fn {user_id, %{metas: metas}} ->
            %{user_id: user_id, metas: metas}
          end)

        json(conn, %{channel: channel, presence: presence, count: length(presence)})

      {:halt, conn} ->
        conn
    end
  end

  # Unlike a socket, this has no rate limit: only a service key reaches it, and
  # that key already allows anything the API can do. The caller is a trusted
  # backend; throttling it would drop its messages silently.
  def broadcast(conn, params) do
    case require_service_key(conn) do
      {:ok, _claims} ->
        case broadcast_params(params) do
          {:ok, channel, event, payload} ->
            KonetWeb.Endpoint.broadcast("room:#{channel}", event, payload)
            Metrics.message_sent()
            Konet.History.record(channel, event, payload)
            json(conn, %{ok: true, channel: channel, event: event})

          {:error, reason} ->
            # Phoenix used to answer a missing field with a 400 page that was
            # not JSON (no matching action clause), and said nothing of which
            # field was wrong.
            conn |> put_status(:bad_request) |> json(%{error: reason})
        end

      {:halt, conn} ->
        conn
    end
  end

  defp broadcast_params(params) do
    channel = params["channel"]
    event = params["event"]

    cond do
      not (is_binary(channel) and channel != "") ->
        {:error, "channel is required: a non-empty string, without the room: prefix"}

      not (is_binary(event) and event != "") ->
        {:error, "event is required: a non-empty string"}

      not Map.has_key?(params, "payload") ->
        {:error, "payload is required"}

      true ->
        {:ok, channel, event, params["payload"]}
    end
  end

  def metrics(conn, _params) do
    case require_service_key(conn) do
      {:ok, _claims} ->
        m = Metrics.get()

        json(conn, %{
          connections: m.connections,
          messages_total: m.messages_total,
          messages_per_second: m.messages_rate,
          uptime_seconds: DateTime.diff(DateTime.utc_now(), m.started_at, :second),
          channels: length(ChannelRegistry.list())
        })

      {:halt, conn} ->
        conn
    end
  end

  def prometheus(conn, _params) do
    case require_service_key(conn) do
      {:ok, _claims} ->
        m = Metrics.get()
        uptime = DateTime.diff(DateTime.utc_now(), m.started_at, :second)

        body = """
        # HELP konet_connections Current WebSocket connections
        # TYPE konet_connections gauge
        konet_connections #{m.connections}
        # HELP konet_channels Active channels
        # TYPE konet_channels gauge
        konet_channels #{length(ChannelRegistry.list())}
        # HELP konet_messages_total Messages broadcast since boot
        # TYPE konet_messages_total counter
        konet_messages_total #{m.messages_total}
        # HELP konet_messages_per_second Messages broadcast in the last second
        # TYPE konet_messages_per_second gauge
        konet_messages_per_second #{m.messages_rate}
        # HELP konet_uptime_seconds Seconds since boot
        # TYPE konet_uptime_seconds counter
        konet_uptime_seconds #{uptime}
        """

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(200, body)

      {:halt, conn} ->
        conn
    end
  end

  defp require_service_key(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] ->
        case Auth.verify(token) do
          {:ok, %{"role" => "service"} = claims} ->
            {:ok, claims}

          _ ->
            {:halt, send_unauthorized(conn, "invalid or insufficient token")}
        end

      _ ->
        {:halt, send_unauthorized(conn, "missing Authorization: Bearer <service_key>")}
    end
  end

  defp send_unauthorized(conn, reason) do
    conn
    |> put_status(:unauthorized)
    |> json(%{error: reason})
    |> halt()
  end
end
