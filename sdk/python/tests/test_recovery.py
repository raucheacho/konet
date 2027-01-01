"""Resuming after a cut, on a server that keeps history.

The server numbers the messages it keeps. These pin what the SDK does with the
numbers: ask for what followed the last one it delivered, and deliver each
message once, in order, whatever beat the replay to the socket.
"""

from __future__ import annotations

import asyncio

from konet.channel import Channel


def _kept(position: str, payload) -> list:
    return [None, position, "room:t", "m", payload]


def _replay(position: str, recovered: bool, *messages) -> dict:
    return {"messages": list(messages), "position": position, "recovered": recovered}


class _Server:
    """Answers each join with the next replay, after the live frames meant to beat it."""

    def __init__(self, *answers: tuple[dict, list]) -> None:
        self.asked: list = []
        self.got: list = []
        self._answers = list(answers)
        self.channel = Channel("room:t", self._send, None, lambda: "1")
        self.channel.on("m", self.got.append)
        self.channel.on(
            "konet:history", lambda p: self.got.append((p["recovered"], p["messages"]))
        )

    async def _send(self, frame: list) -> None:
        if frame[3] != "phx_join":
            return
        self.asked.append(frame[4]["recover"])
        replay, live = self._answers.pop(0)
        reply = {"status": "ok", "response": {"replay": True}}
        self.channel._receive(["1", "1", "room:t", "phx_reply", reply])
        for kept in live:
            self.channel._receive(kept)
        self.channel._receive(["1", None, "room:t", "konet:history", replay])

    async def reconnect(self) -> None:
        self.channel._socket_closed()
        await self.channel._rejoin()


def test_a_reconnect_resumes_after_the_last_message():
    async def scenario():
        server = _Server(
            (_replay("e:1", False, 1), []),
            # 4 and 5 are received live before the replay, which contains 4.
            (_replay("e:4", True, 3, 4), [_kept("e:4", 4), _kept("e:5", 5)]),
            (_replay("e:5", True), []),
        )
        await server.channel.subscribe()
        server.channel._receive(_kept("e:2", 2))
        await server.reconnect()
        assert server.got == [(False, [1]), 2, (True, [3, 4]), 5]
        await server.reconnect()
        assert server.asked == [None, "e:2", "e:5"]

    asyncio.run(scenario())


def test_silent_when_nothing_was_missed_and_not_when_something_was_lost():
    async def scenario():
        server = _Server(
            (_replay("e:5", False), []), (_replay("e:5", True), []), (_replay("f:0", False), [])
        )
        await server.channel.subscribe()
        await server.reconnect()
        assert server.got == []
        await server.reconnect()
        assert server.got == [(False, [])]

    asyncio.run(scenario())


def test_unsubscribe_forgets_the_position():
    async def scenario():
        server = _Server((_replay("e:5", False), []), (_replay("e:5", False), []))
        await server.channel.subscribe()
        await server.channel.unsubscribe()
        await server.channel.subscribe()
        assert server.asked == [None, None]

    asyncio.run(scenario())
