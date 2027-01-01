defmodule KonetWeb.Studio.BroadcastLive do
  use KonetWeb, :live_view

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: "Broadcast",
       channel: "",
       event: "message",
       payload: ~s({"text": "Hello from Studio!"}),
       result: nil
     )}
  end

  @impl true
  def handle_event("broadcast", params, socket) do
    channel = String.trim(params["channel"] || "")
    event = String.trim(params["event"] || "message")
    raw_payload = String.trim(params["payload"] || "{}")

    with {:channel, true} <- {:channel, channel != ""},
         :ok <- Konet.Broadcast.check_event(event),
         {:ok, payload} when is_map(payload) <- Jason.decode(raw_payload),
         {:too_large, false} <- {:too_large, Konet.MessageSize.too_large?(payload)} do
      Konet.Broadcast.publish(channel, event, payload)

      {:noreply,
       assign(socket,
         channel: channel,
         event: event,
         payload: raw_payload,
         result: {:ok, "Broadcast sent to room:#{channel} — event: #{event}"}
       )}
    else
      {:channel, false} -> refuse(socket, "Channel name is required")
      {:error, :reserved_event} -> refuse(socket, "This event name is reserved by Konet")
      {:too_large, true} -> refuse(socket, "The payload is over KONET_MAX_MESSAGE_BYTES")
      _ -> refuse(socket, "The payload must be a JSON object")
    end
  end

  defp refuse(socket, reason), do: {:noreply, assign(socket, result: {:error, reason})}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="page">
      <h2 class="page-title">Broadcast</h2>
      <p class="subtitle">Send a message to any channel from the Studio.</p>

      <form phx-submit="broadcast" class="broadcast-form">
        <div class="form-field">
          <label class="form-label">Channel</label>
          <input
            type="text"
            name="channel"
            value={@channel}
            placeholder="lobby"
            class="form-input mono"
            autocomplete="off"
          />
          <div class="form-hint">Without the <span class="mono">room:</span> prefix</div>
        </div>

        <div class="form-field">
          <label class="form-label">Event</label>
          <input
            type="text"
            name="event"
            value={@event}
            placeholder="message"
            class="form-input mono"
            autocomplete="off"
          />
        </div>

        <div class="form-field">
          <label class="form-label">Payload (JSON)</label>
          <textarea
            name="payload"
            rows="6"
            class="form-input mono"
            placeholder='{"key": "value"}'
          ><%= @payload %></textarea>
        </div>

        <button type="submit" class="btn btn-primary">Send Broadcast</button>
      </form>

      <%= if @result do %>
        <div class={"result-banner result-#{if elem(@result, 0) == :ok, do: "ok", else: "err"}"}>
          <%= elem(@result, 1) %>
        </div>
      <% end %>
    </div>
    """
  end
end
