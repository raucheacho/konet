defmodule KonetWeb.RoomChannel do
  use Phoenix.Channel
  alias Konet.{Broadcast, Presence, Metrics, ChannelRegistry, History, MessageSize, RateLimiter}

  @impl true
  def join("room:" <> room_id, params, socket) do
    topic = "room:" <> room_id

    with {:ok, requested} <- parse_binary_mode(params),
         :ok <- authorize(socket, topic, room_id),
         {:ok, prefix} <- sender_prefix(requested, socket.assigns.user_id),
         {:ok, mode} <- claim_binary_mode(topic, requested) do
      send(self(), {:after_join, room_id})
      ChannelRegistry.channel_joined(room_id)
      Konet.Webhooks.emit("member_joined", %{room: room_id, user: socket.assigns.user_id})
      log_event("join", %{room: room_id, user: socket.assigns.user_id})

      can_publish = can_publish?(socket.assigns.publish, topic)
      recover = recover(params)

      socket =
        socket
        |> assign(:room_id, room_id)
        |> assign(:binary_mode, mode)
        |> assign(:sender_prefix, prefix)
        |> assign(:can_publish, can_publish)
        |> assign(:recover, recover)

      reply = %{
        binary_mode: Atom.to_string(mode),
        can_publish: can_publish,
        replay: recover != :no and History.enabled?()
      }

      {:ok, reply, socket}
    else
      {:error, %{reason: reason}} = refused ->
        Metrics.refused(:join, reason)
        refused
    end
  end

  # A client that can resume says so by sending "recover", null the first time
  # and then the position of the last message it saw. It is always answered with
  # a konet:history, announced by `replay` in the join reply, so that it can hold
  # back live messages until what came before them is there. One that does not
  # gets a konet:history only when the room has messages.
  defp recover(%{"recover" => position}), do: {:since, position}
  defp recover(_params), do: :no

  # The binary mode is a join parameter rather than an event because it cannot
  # change under a member: see Konet.BinaryMode for why it belongs to the topic.
  defp parse_binary_mode(params) do
    case Konet.BinaryMode.parse((is_map(params) && params["binary_mode"]) || nil) do
      {:ok, mode} -> {:ok, mode}
      {:error, :invalid} -> {:error, %{reason: "invalid_binary_mode"}}
    end
  end

  # In :multiplex mode every frame is relayed with its sender in front:
  #
  #     <<byte_size(user_id)::8, user_id::binary, data::binary>>
  #
  # With several members sending at once, a receiver has nothing else to tell
  # the streams apart by — in :exclusive mode the floor holder is the sender,
  # in :multiplex there is no holder. The server writes it rather than the
  # client because only the server knows it for certain: it is the token's
  # `sub`, which a client cannot forge, where an id the client put in its own
  # data could be anyone's.
  #
  # Built once here so the hot path only concatenates. One length byte, like
  # every size in Phoenix's framing, so an id over 255 bytes cannot be carried
  # and such a member is refused at join rather than relayed truncated.
  defp sender_prefix(:exclusive, _user_id), do: {:ok, nil}

  defp sender_prefix(:multiplex, user_id) when is_binary(user_id) and byte_size(user_id) <= 255,
    do: {:ok, <<byte_size(user_id)::8, user_id::binary>>}

  defp sender_prefix(:multiplex, _user_id), do: {:error, %{reason: "invalid_sender_id"}}

  defp authorize(socket, topic, room_id) do
    if authorized?(socket, topic) do
      :ok
    else
      log_event("join_denied", %{room: room_id, user: socket.assigns.user_id})
      {:error, %{reason: "unauthorized"}}
    end
  end

  defp claim_binary_mode(topic, requested) do
    case Konet.BinaryMode.claim(topic, requested) do
      {:ok, mode} ->
        {:ok, mode}

      # Named so the client can tell a misconfigured room from a refused token,
      # and with the mode in force so it can say which side is wrong.
      {:error, {:mismatch, current}} ->
        {:error, %{reason: "binary_mode_mismatch", binary_mode: Atom.to_string(current)}}

      # The ceiling is in the reply so a client can say why, not just that.
      {:error, {:full, max}} ->
        {:error, %{reason: "topic_full", max_members: max}}
    end
  end

  # A token with no "channels" claim (e.g. the shared anon/service key) can join
  # any room — same as today's behavior. A token scoped with a "channels" claim
  # (minted by the developer's own backend using the jwt_secret) may only join
  # the topics it lists. Entries may end in "*" for prefix matching
  # ("room:user-42:*" allows every room under that namespace) so one token can
  # cover a per-user namespace without minting a token per room.
  defp authorized?(socket, topic) do
    case socket.assigns[:channels] do
      allowed when is_list(allowed) -> Enum.any?(allowed, &topic_allowed?(&1, topic))
      _ -> true
    end
  end

  # The "publish" claim bounds sending the way "channels" bounds joining, with
  # the same patterns. Absent, every member may send, as before the claim
  # existed. Present but not a list, nobody may: a mistake in a token must not
  # open a right. Decided once at join, so the binary path only reads an assign.
  defp can_publish?(:error, _topic), do: true

  defp can_publish?({:ok, allowed}, topic) when is_list(allowed),
    do: Enum.any?(allowed, &topic_allowed?(&1, topic))

  defp can_publish?({:ok, _malformed}, _topic), do: false

  defp topic_allowed?(pattern, topic) when is_binary(pattern) do
    case String.split(pattern, "*", parts: 2) do
      [^topic] -> true
      [prefix, ""] -> String.starts_with?(topic, prefix)
      _ -> false
    end
  end

  defp topic_allowed?(_, _), do: false

  @impl true
  def handle_info({:after_join, room_id}, socket) do
    {:ok, _} =
      Presence.track(socket.topic, socket.assigns.user_id, %{
        online_at: System.system_time(:second),
        room: room_id,
        role: socket.assigns.role
      })

    push(socket, "presence_state", Presence.members(socket.topic))

    if History.enabled?(), do: push_history(socket, room_id)

    # Frees the member list just sent: in a large room it weighs more than all
    # the rest of this process, which may have nothing else to do for a while.
    {:noreply, socket, :hibernate}
  end

  defp push_history(%{assigns: %{recover: {:since, position}}} = socket, room_id),
    do: push(socket, "konet:history", History.replay(room_id, position))

  defp push_history(socket, room_id) do
    case History.replay(room_id, nil) do
      %{messages: []} -> :ok
      replay -> push(socket, "konet:history", replay)
    end
  end

  # A message over KONET_MAX_MESSAGE_BYTES, renamed and emptied by
  # KonetWeb.Serializer. First, since its size is wrong whoever sends it.
  @impl true
  def handle_in("konet:oversized", {:binary, _}, socket),
    do: refuse_binary(socket, "message_too_large")

  def handle_in("konet:oversized", _payload, socket),
    do: refuse(socket, "message_too_large", %{max_bytes: MessageSize.max_bytes()})

  # A member without the right to publish. Above every clause that sends, so none
  # of them has to ask.
  def handle_in(event, payload, %{assigns: %{can_publish: false, binary_mode: mode}} = socket)
      when (event == "broadcast" and is_map_key(payload, "event") and
              is_map_key(payload, "payload")) or
             (event == "konet:floor_acquire" and mode == :exclusive),
      do: refuse(socket, "publish_denied")

  def handle_in(_event, {:binary, _data}, %{assigns: %{can_publish: false}} = socket),
    do: refuse_binary(socket, "publish_denied")

  def handle_in("broadcast", %{"event" => event, "payload" => payload}, socket)
      when is_binary(event) and is_map(payload) do
    with :ok <- RateLimiter.check_message(socket.assigns.socket_id),
         :ok <- Broadcast.check_event(event) do
      # Every accepted broadcast writing to LogBuffer makes that one GenServer
      # the serialization point for the whole server under load. Kept on by
      # default because the Studio Logs page is most of its value, but a
      # high-throughput deployment can turn it off with
      # KONET_LOG_BROADCASTS=false without losing the low-rate join/leave and
      # floor entries.
      if log_broadcasts?(),
        do: log_event("broadcast", %{room: socket.assigns.room_id, event: event})

      Broadcast.publish(socket.assigns.room_id, event, payload)
      {:noreply, socket}
    else
      {:error, reason} -> reply_refused(socket, Atom.to_string(reason))
    end
  end

  def handle_in("presence_state", _payload, socket) do
    {:reply, {:ok, Presence.members(socket.topic)}, socket}
  end

  # ── Parole exclusive ────────────────────────────────────────────────────
  #
  # Half-duplex media needs an arbiter, and the channel process is the only
  # place where "who is sending" can be decided without an extra round trip:
  # the client that presses gets its answer on the connection it already has.
  #
  # Only in :exclusive mode. A :multiplex topic has no floor at all — not one
  # that is always granted, but none: Konet.Floor is never written for it, so
  # no holder is announced, swept, or reported to the webhook.

  def handle_in("konet:floor_" <> _, _payload, %{assigns: %{binary_mode: :multiplex}} = socket) do
    {:reply, {:error, %{reason: "floor_disabled", binary_mode: "multiplex"}}, socket}
  end

  def handle_in("konet:floor_acquire", _payload, socket) do
    topic = socket.topic
    user_id = socket.assigns.user_id

    case Konet.Floor.acquire(topic, user_id) do
      {:ok, ^user_id, since} ->
        # Announced to everyone, including the holder: subscribers need to know
        # a stream is starting before its first frame arrives, and the holder
        # sees the same `holder` and `since` as everyone else. Exclusive frames
        # carry no holder id; this announcement is what names their sender.
        #
        # `since` is the moment the floor was actually taken, reported by Floor
        # itself — not "now". They differ on a duplicate press, and a listener
        # joining mid-stream needs the former to show how long someone has been
        # talking.
        broadcast!(socket, "konet:floor", %{holder: user_id, since: since})
        log_event("floor_acquire", %{room: socket.assigns.room_id, user: user_id})
        {:reply, {:ok, %{holder: user_id, since: since}}, socket}

      {:error, {:held, other}} ->
        {:reply, {:error, %{reason: "floor_held", holder: other}}, socket}
    end
  end

  def handle_in("konet:floor_release", _payload, socket) do
    topic = socket.topic
    user_id = socket.assigns.user_id

    case Konet.Floor.release(topic, user_id) do
      :ok ->
        broadcast!(socket, "konet:floor", %{holder: nil, since: now_ms()})
        log_event("floor_release", %{room: socket.assigns.room_id, user: user_id})
        {:reply, :ok, socket}

      {:error, :not_holder} ->
        {:reply, {:error, %{reason: "not_holder"}}, socket}
    end
  end

  # ── Trames binaires ─────────────────────────────────────────────────────
  #
  # The hot path. At 20 ms frames this runs 50 times a second per sender, so
  # it does the least possible: check the right to send, fan out. That right is
  # the floor in :exclusive mode and membership in :multiplex mode, read from
  # the mode cached at join — no table lookup at all for the latter.
  # Deliberately absent, and each for a reason —
  #
  #   * History: buffering 50 frames a second would blow up the ETS table for
  #     a replay nobody can use. Recording audio is a durable-storage problem,
  #     not a replay-buffer one.
  #   * Per-frame logging: this is exactly the hot-path logging the audit
  #     flagged, and audio is where it would first hurt.
  #   * Rate limiting per message: the budget below is per socket, so it stops
  #     one client flooding. It does not bound a topic: in :multiplex mode every
  #     member sends, and the fan-out grows with the square of the members.
  #
  # `broadcast!` with a {:binary, _} payload takes Phoenix's fastlane: the
  # frame is encoded once and written to every subscriber's socket without
  # passing through their channel processes.
  def handle_in(event, {:binary, data}, socket) do
    if may_send_binary?(socket) do
      case RateLimiter.check_binary(socket.assigns.socket_id) do
        :ok ->
          Metrics.message_sent()
          # `broadcast_from!`, not `broadcast!`: sending a talker their own
          # audio back is echo, and on a phone it is echo at speaker volume.
          broadcast_from!(socket, event, {:binary, stamp(socket, data)})
          {:noreply, socket}

        {:error, :rate_limited} ->
          drop_binary(socket, "rate_limited")
      end
    else
      drop_binary(socket, "floor_required")
    end
  end

  # Anything the clauses above don't understand — a typo'd event, a malformed
  # "broadcast" payload, or a binary frame (the transport decodes those into a
  # {:binary, data} payload that matches no clause here) — used to raise
  # FunctionClauseError, which takes the channel process down and drops the
  # client's connection. A client sending one bad frame should get an error
  # back, not lose its socket.
  def handle_in(event, _payload, socket) do
    log_event("unhandled_in", %{room: socket.assigns[:room_id], event: event})
    reply_refused(socket, "unsupported_event", %{event: event})
  end

  # A message refused for what it is. The attempt is charged to the socket's
  # budget first, or refusals would be free and a client could insist without
  # limit.
  defp refuse(socket, reason, details \\ %{}) do
    case RateLimiter.check_message(socket.assigns.socket_id) do
      :ok -> reply_refused(socket, reason, details)
      {:error, :rate_limited} -> reply_refused(socket, "rate_limited")
    end
  end

  defp reply_refused(socket, reason, details \\ %{}) do
    Metrics.refused(:message, reason)
    {:reply, {:error, Map.put(details, :reason, reason)}, socket}
  end

  # The same for a binary frame, on its own budget.
  defp refuse_binary(socket, reason) do
    case RateLimiter.check_binary(socket.assigns.socket_id) do
      :ok -> drop_binary(socket, reason)
      {:error, :rate_limited} -> drop_binary(socket, "rate_limited")
    end
  end

  # A refused frame gets a reply — the only way its sender can learn it was
  # dropped — but at most one per reason per second. A client that keeps
  # sending after losing the floor, or past its budget, would otherwise get
  # fifty error replies a second back, doubling the traffic it is causing.
  # The SDKs surface these replies as a `binary_error` event.
  @refusal_interval_ms 1_000

  defp drop_binary(socket, reason) do
    Metrics.refused(:binary, reason)
    now = System.monotonic_time(:millisecond)
    refused = Map.get(socket.assigns, :binary_refused_at, %{})

    case refused do
      %{^reason => last} when now - last < @refusal_interval_ms ->
        {:noreply, socket}

      _ ->
        socket = assign(socket, :binary_refused_at, Map.put(refused, reason, now))
        {:reply, {:error, %{reason: reason}}, socket}
    end
  end

  defp stamp(%{assigns: %{sender_prefix: nil}}, data), do: data
  defp stamp(%{assigns: %{sender_prefix: prefix}}, data), do: <<prefix::binary, data::binary>>

  defp may_send_binary?(%{assigns: %{binary_mode: :multiplex}}), do: true
  defp may_send_binary?(socket), do: Konet.Floor.holds?(socket.topic, socket.assigns.user_id)

  defp now_ms, do: System.system_time(:millisecond)

  @impl true
  #
  # Phoenix calls terminate/2 for a join that was refused too. Such a channel
  # never joined anything — no room_id was assigned — so there is nothing to
  # release, and announcing it used to emit a `member_left` webhook with
  # `room: nil` and decrement a registry entry named "unknown".
  def terminate(_reason, %{assigns: assigns}) when not is_map_key(assigns, :room_id), do: :ok

  def terminate(_reason, socket) do
    # A holder who disappears mid-sentence — the tunnel case, and the common
    # one — must not leave the topic muted. Konet.Floor's monitor would free
    # the entry anyway; releasing here also tells the others to stop showing
    # someone as talking.
    #
    # Konet.BinaryMode needs no such call: it monitors this process.
    #
    # Only if this channel is the holder, not merely the same user: their
    # other connection may be the one talking, and a stale socket timing out
    # after a reconnect would otherwise cut it off.
    user_id = socket.assigns.user_id

    if socket.assigns[:binary_mode] == :exclusive &&
         Konet.Floor.release(socket.topic, user_id, self()) == :ok do
      broadcast!(socket, "konet:floor", %{holder: nil, since: now_ms()})
    end

    # No connection counting here: this runs once per *channel*, and pairing it
    # with the per-*socket* increment in UserSocket made the gauge drift to zero
    # on any client that joined more than one room. Konet.Metrics monitors the
    # socket process instead.
    ChannelRegistry.channel_left(socket.assigns.room_id)

    Konet.Webhooks.emit("member_left", %{
      room: socket.assigns.room_id,
      user: socket.assigns.user_id
    })

    log_event("leave", %{room: socket.assigns.room_id, user: socket.assigns.user_id})
    :ok
  end

  defp log_event(type, data) do
    Konet.LogBuffer.record(type, data)
  end

  defp log_broadcasts?, do: Application.get_env(:konet, :log_broadcasts, true) != false
end
