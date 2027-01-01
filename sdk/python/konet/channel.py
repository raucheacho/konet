from __future__ import annotations

import asyncio
import time
from collections import defaultdict
from typing import Any, Callable, Awaitable, Literal

from .binary import split_sender

EventHandler = Callable[[Any], Awaitable[None] | None]
#: How binary frames are shared on a topic. ``"exclusive"``: one sender at a
#: time, arbitrated by the floor — push-to-talk. ``"multiplex"``: every member
#: sends whenever it likes, with no floor at all — a call.
BinaryMode = Literal["exclusive", "multiplex"]
_BINARY_MODES = ("exclusive", "multiplex")

# Binary pushes carry refs with this prefix, so a refusal can be recognised
# without remembering anything per frame.
_BINARY_REF_PREFIX = "b"
# Refusals of the same reason closer together than this are reported once.
_BINARY_ERROR_INTERVAL = 1.0
# Konet answers a broadcast only when it refuses it, so a send silent for this
# long is assumed to have gone through and stops being tracked.
_SEND_REPLY_GRACE = 10.0
#: Handles an incoming binary frame.
BinaryHandler = Callable[[bytes], Awaitable[None] | None]
#: Handles an incoming binary frame and who sent it: the member's user id,
#: stamped by the server, on a ``"multiplex"`` topic; ``""`` on an
#: ``"exclusive"`` one, where the floor holder is the sender.
BinarySenderHandler = Callable[[bytes, str], Awaitable[None] | None]


class KonetRequestError(RuntimeError):
    """A refused request — :meth:`Channel.acquire_floor`, :meth:`Channel.release_floor`.

    A ``RuntimeError``, so code that caught one before keeps working. ``reason``
    is the server's reason (``"floor_held"``, ``"not_holder"``,
    ``"floor_disabled"``, ``"publish_denied"``…) and ``holder`` names who holds the floor when the
    reason is ``"floor_held"``::

        try:
            await channel.acquire_floor()
        except KonetRequestError as exc:
            if exc.reason == "floor_held":
                print(f"{exc.holder} is talking")
    """

    def __init__(self, event: str, reason: str, holder: str | None = None) -> None:
        self.event = event
        self.reason = reason
        self.holder = holder
        message = f"{event} refused: {reason}"
        if holder:
            message += f" (held by {holder})"
        super().__init__(message)


def _is_after(position: str, other: str | None) -> bool:
    """Whether a position, ``"<epoch>:<number>"``, comes after another."""
    if other is None:
        return True
    epoch, _, number = position.partition(":")
    other_epoch, _, other_number = other.partition(":")
    return epoch != other_epoch or int(number) > int(other_number)


class Channel:
    def __init__(
        self,
        topic: str,
        send_fn: Callable,
        send_binary_fn: Callable,
        next_ref: Callable[[], str],
        binary_mode: BinaryMode | None = None,
    ) -> None:
        if binary_mode is not None and binary_mode not in _BINARY_MODES:
            raise ValueError(f"unknown binary mode {binary_mode!r}")
        self.topic = topic
        # Sent on every join, reconnects included: the server forgets a topic's
        # mode once it empties, so a rejoin without it would come back as
        # whatever the server defaults to. None means the server default.
        self.requested_binary_mode: BinaryMode | None = binary_mode
        self._binary_mode: BinaryMode | None = None
        self._can_publish: bool | None = None
        self._state: str = "idle"  # idle | joining | joined | errored
        self._send_fn = send_fn
        self._send_binary_fn = send_binary_fn
        self._next_ref = next_ref
        self._join_ref: str | None = None
        self._handlers: dict[str, list[EventHandler]] = defaultdict(list)
        # Kept apart from _handlers because a binary event delivers bytes, not
        # a decoded payload, and mixing them would force every handler to
        # check a type it already knows.
        # Each entry remembers whether its handler wants the sender, so one list
        # keeps registration order across on_binary and on_binary_from.
        self._binary_handlers: dict[str, list[tuple[Callable, bool]]] = defaultdict(list)
        self._reply_futures: dict[str, asyncio.Future] = {}
        # Whether the application wants this channel joined. Survives socket
        # drops, so a reconnect knows what to restore; cleared only by
        # unsubscribe(), so a channel the caller deliberately left is never
        # silently re-joined.
        self._wants_join = False
        # Where this client is in the room's history: the position of the last
        # message it delivered. Sent on every join, so that a reconnect gets what
        # it missed. Forgotten by unsubscribe(): coming back later is a fresh
        # start.
        self._position: str | None = None
        # Live messages received before the replay of what came before them. None
        # when there is nothing to wait for.
        self._held: list[list] | None = None
        # When each binary refusal reason was last reported (monotonic seconds).
        self._binary_error_at: dict[str, float] = {}
        # The sends still within _SEND_REPLY_GRACE, by ref: (event, payload, timer).
        self._pending_sends: dict[str, tuple[str, Any, asyncio.TimerHandle]] = {}

    @property
    def binary_mode(self) -> BinaryMode | None:
        """The mode the server confirmed for this topic, or None until joined.

        A server older than the mode reports nothing and is read as
        ``"exclusive"``, which is what it always did.
        """
        return self._binary_mode

    @property
    def can_publish(self) -> bool | None:
        """Whether this client may send here, from its token's ``publish`` claim.

        None means unknown: the channel is not joined, or the server is older
        than the claim and lets every member send. Test ``is False`` to treat
        the client as a listener.
        """
        return self._can_publish

    def _join_payload(self) -> dict:
        payload: dict = {"recover": self._position}
        if self.requested_binary_mode is not None:
            payload["binary_mode"] = self.requested_binary_mode
        return payload

    async def subscribe(self) -> None:
        self._wants_join = True

        if self._state in ("joined", "joining"):
            return

        self._state = "joining"
        ref = self._next_ref()
        self._join_ref = ref
        self._held = []

        loop = asyncio.get_running_loop()
        fut: asyncio.Future = loop.create_future()
        self._reply_futures[ref] = fut

        try:
            await self._send_fn([ref, ref, self.topic, "phx_join", self._join_payload()])
        except Exception:
            self._state = "errored"
            self._reply_futures.pop(ref, None)
            raise

        try:
            reply = await asyncio.wait_for(fut, timeout=10.0)
        except (asyncio.TimeoutError, ConnectionError):
            self._state = "errored"
            self._reply_futures.pop(ref, None)
            raise

        # A reply from a join that a reconnect already superseded.
        if self._join_ref != ref:
            return

        if reply.get("status") == "ok":
            self._state = "joined"
            response = reply.get("response")
            mode = response.get("binary_mode") if isinstance(response, dict) else None
            self._binary_mode = mode or "exclusive"
            allowed = response.get("can_publish") if isinstance(response, dict) else None
            self._can_publish = allowed if isinstance(allowed, bool) else None
            if not (isinstance(response, dict) and response.get("replay")):
                self._release_held()
        else:
            self._state = "errored"
            self._held = None
            # _wants_join stays set: a rejection is often a stale or expired
            # token, and the next reconnect should try again with whatever
            # token the client holds by then.
            raise RuntimeError(f"Failed to join {self.topic}: {reply.get('response')}")

    async def unsubscribe(self) -> None:
        self._wants_join = False
        self._position = None
        self._held = None

        if self._state != "joined":
            self._state = "idle"
            self._join_ref = None
            return

        ref = self._next_ref()
        self._state = "idle"
        join_ref = self._join_ref
        self._join_ref = None
        await self._send_fn([join_ref, ref, self.topic, "phx_leave", {}])

    def on(self, event: str, handler: EventHandler) -> Callable[[], None]:
        """Register an event handler. Returns an unsubscribe callable."""
        self._handlers[event].append(handler)

        def off() -> None:
            try:
                self._handlers[event].remove(handler)
            except ValueError:
                pass  # already removed

        return off

    async def send(self, event: str, payload: Any = None) -> None:
        """Broadcast an event to every member, the sender included.

        The server does not acknowledge it. A refusal (``"rate_limited"``,
        ``"publish_denied"``, ``"message_too_large"``) is reported as a ``"send_error"`` event carrying
        ``{"topic", "event", "payload", "reason"}``.
        """
        if self._state != "joined":
            raise RuntimeError(f"Channel {self.topic} is not joined")

        ref = self._next_ref()
        body = payload or {}
        timer = asyncio.get_running_loop().call_later(
            _SEND_REPLY_GRACE, self._pending_sends.pop, ref, None
        )
        self._pending_sends[ref] = (event, body, timer)
        try:
            await self._send_fn(
                [self._join_ref, ref, self.topic, "broadcast", {"event": event, "payload": body}]
            )
        except BaseException:
            self._forget_send(ref)
            raise

    def _forget_send(self, ref: str) -> tuple[str, Any, asyncio.TimerHandle] | None:
        pending = self._pending_sends.pop(ref, None)
        if pending is not None:
            pending[2].cancel()
        return pending

    async def send_binary(self, event: str, data: bytes) -> None:
        """Send a binary frame — audio, or anything else at a media rate.

        Three things differ from :meth:`send`, and all follow from the rate:
        Phoenix frames it natively instead of base64 inside JSON, the server
        never acknowledges it, and in ``"exclusive"`` mode it is refused unless
        this client holds the channel's floor — take it with
        :meth:`acquire_floor` first. In ``"multiplex"`` mode any member may send
        at any time, and receivers learn who sent each frame through
        :meth:`on_binary_from`. A refused frame is reported as a
        ``"binary_error"`` event (``{"topic", "reason"}``), at most once per
        reason per second.
        """
        if self._state != "joined":
            raise RuntimeError(f"Channel {self.topic} is not joined")

        # Not tracked like send(): at fifty frames a second, a future per frame
        # would cost more than the frames do. The ref's prefix is enough to
        # recognise a refusal; see the "binary_error" event.
        await self._send_binary_fn(
            self._join_ref, _BINARY_REF_PREFIX + self._next_ref(), self.topic, event, data
        )

    def on_binary(self, event: str, handler: BinaryHandler) -> Callable[[], None]:
        """Register a handler for binary frames. Returns an unsubscribe callable."""
        return self._add_binary(event, (handler, False))

    def on_binary_from(self, event: str, handler: BinarySenderHandler) -> Callable[[], None]:
        """Register a handler for binary frames that also receives the sender.

        On a ``"multiplex"`` topic, where several members send at once, the
        sender is the only way to tell the streams apart — one decoder per
        sender, for instance. Returns an unsubscribe callable.
        """
        return self._add_binary(event, (handler, True))

    def _add_binary(self, event: str, entry: tuple[Callable, bool]) -> Callable[[], None]:
        self._binary_handlers[event].append(entry)

        def off() -> None:
            try:
                self._binary_handlers[event].remove(entry)
            except ValueError:
                pass  # already removed

        return off

    async def acquire_floor(self) -> str:
        """Claim the right to send on this channel.

        At most one member holds it at a time, which is how half-duplex media —
        push-to-talk — is arbitrated. Returns the holder, which is this client
        on success; raises naming whoever already holds it otherwise. Only in
        ``"exclusive"`` mode: a ``"multiplex"`` topic has no floor, and the
        server refuses with ``floor_disabled``.
        """
        response = await self._request("konet:floor_acquire")
        return response.get("holder", "")

    async def release_floor(self) -> None:
        """Give the floor back. Only the holder may."""
        await self._request("konet:floor_release")

    async def _request(self, event: str) -> dict:
        """A push that expects a reply, unlike the fire-and-forget send()."""
        if self._state != "joined":
            raise RuntimeError(f"Channel {self.topic} is not joined")

        ref = self._next_ref()
        fut: asyncio.Future = asyncio.get_running_loop().create_future()
        self._reply_futures[ref] = fut

        await self._send_fn([self._join_ref, ref, self.topic, event, {}])

        try:
            reply = await asyncio.wait_for(fut, timeout=10.0)
        except asyncio.TimeoutError:
            self._reply_futures.pop(ref, None)
            raise RuntimeError(f"{event}: no reply") from None
        except ConnectionError:
            self._reply_futures.pop(ref, None)
            raise

        if reply.get("status") != "ok":
            refusal = reply.get("response") or {}
            raise KonetRequestError(event, refusal.get("reason") or "refused", refusal.get("holder"))

        return reply.get("response") or {}

    # ── Reconnection hooks, called by KonetClient ───────────────────────────

    def _socket_closed(self) -> None:
        """The socket went away, taking the server-side join with it.

        Marks the channel as no longer joined so send() fails loudly instead of
        writing into a dead topic, and tells the next _rejoin() what to restore.
        """
        if self._state in ("joined", "joining"):
            self._state = "idle"
        self._join_ref = None
        self._binary_mode = None
        self._can_publish = None
        self._held = None

        # Anything waiting on a reply will never get one: the socket that
        # carried the request is gone. Fail them rather than let them sit until
        # their 10s timeout.
        # A refusal can no longer arrive for a send on the dead socket.
        sends, self._pending_sends = self._pending_sends, {}
        for _event, _payload, timer in sends.values():
            timer.cancel()

        pending, self._reply_futures = self._reply_futures, {}
        for fut in pending.values():
            if not fut.done():
                fut.set_exception(
                    ConnectionError(f"socket closed before {self.topic} replied")
                )

    async def _rejoin(self) -> None:
        """The socket is (re)open — restore the join the server lost."""
        if not self._wants_join:
            return
        if self._state in ("joined", "joining"):
            return
        await self.subscribe()

    # ── Inbound dispatch ────────────────────────────────────────────────────

    def _receive_binary(self, event: str, data: bytes) -> None:
        """Called by the client when a binary frame arrives for this topic."""
        # Several members send at once on a multiplex topic, so the server puts
        # the sender in front of every frame. Keyed on the *confirmed* mode: a
        # server older than modes accepts the join, stays exclusive, and stamps
        # nothing.
        sender = ""
        if self._binary_mode == "multiplex":
            split = split_sender(data)
            if split is None:
                return
            sender, data = split

        for handler, wants_sender in list(self._binary_handlers.get(event, [])):
            result = handler(data, sender) if wants_sender else handler(data)
            if asyncio.iscoroutine(result):
                asyncio.create_task(result)

    def _send_refused(self, sent: tuple[str, Any, asyncio.TimerHandle], payload: Any) -> None:
        """Report a refused send() as a ``"send_error"`` event."""
        if not isinstance(payload, dict) or payload.get("status") == "ok":
            return
        response = payload.get("response")
        reason = (response.get("reason") if isinstance(response, dict) else None) or "unknown"

        event, body, _timer = sent
        self._emit(
            "send_error",
            {"topic": self.topic, "event": event, "payload": body, "reason": reason},
        )

    def _binary_refused(self, payload: Any) -> None:
        """Report a refused binary frame as a ``"binary_error"`` event.

        They used to vanish without a trace — lost audio, impossible to
        diagnose. The server already answers at most once per reason per
        second; the same window here keeps an older server, which answers every
        frame, from flooding the application. Handlers receive
        ``{"topic": ..., "reason": ...}``.
        """
        if not isinstance(payload, dict) or payload.get("status") == "ok":
            return
        response = payload.get("response")
        reason = (response.get("reason") if isinstance(response, dict) else None) or "unknown"

        now = time.monotonic()
        last = self._binary_error_at.get(reason)
        if last is not None and now - last < _BINARY_ERROR_INTERVAL:
            return
        self._binary_error_at[reason] = now

        self._emit("binary_error", {"topic": self.topic, "reason": reason})

    def _receive(self, frame: list) -> None:
        """Called by the client when a message arrives for this topic."""
        join_ref, ref, _topic, event, payload = frame

        # Only a message the server keeps in history has a position, in ref. A
        # reply or a push has a join_ref, which also tells the server's own
        # konet:history from a broadcast someone gave that name.
        if join_ref is None and ref is not None:
            if self._held is not None:
                self._held.append(frame)
            else:
                self._position = ref
                self._emit(event, payload)
            return
        if join_ref is not None and event == "konet:history":
            self._replayed(payload)
            return

        if event == "phx_reply":
            fut = self._reply_futures.pop(ref, None)
            if fut and not fut.done():
                fut.set_result(payload if isinstance(payload, dict) else {})
            elif fut is None and isinstance(ref, str) and ref.startswith(_BINARY_REF_PREFIX):
                self._binary_refused(payload)
            elif fut is None:
                sent = self._forget_send(ref)
                if sent is not None:
                    self._send_refused(sent, payload)
            return

        if event == "phx_error":
            self._state = "errored"
        elif event == "phx_close":
            self._state = "idle"

        self._emit(event, payload)

    def _emit(self, event: str, payload: Any) -> None:
        for handler in list(self._handlers.get(event, [])):
            result = handler(payload)
            if asyncio.iscoroutine(result):
                asyncio.create_task(result)

    def _replayed(self, replay: dict) -> None:
        """What was broadcast while this client was not there."""
        resuming = self._position is not None
        self._position = replay.get("position")

        # Nothing missed is not worth an event; something lost is, even when
        # there is nothing left to show for it.
        if replay.get("messages") or (resuming and not replay.get("recovered")):
            self._emit("konet:history", replay)
        self._release_held()

    def _release_held(self) -> None:
        """Deliver the live messages held back, minus those the replay contained."""
        held, self._held = self._held or [], None
        for _join_ref, ref, _topic, event, payload in held:
            if _is_after(ref, self._position):
                self._position = ref
                self._emit(event, payload)
