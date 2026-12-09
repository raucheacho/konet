"""Refused sends and refused requests.

The server answers a broadcast only when it refuses it. These pin how the SDK
surfaces that refusal: a "send_error" event for send(), a KonetRequestError for
the floor.
"""

from __future__ import annotations

import asyncio

import pytest

from konet import KonetRequestError
from konet.channel import Channel


def _reply(ref: str, response: dict, status: str = "error") -> list:
    return [None, ref, "room:t", "phx_reply", {"status": status, "response": response}]


def _channel(ref: str) -> Channel:
    async def send(_frame):
        return None

    channel = Channel("room:t", send, None, lambda: ref)
    channel._state = "joined"
    return channel


def test_refused_send_is_reported_as_send_error():
    async def scenario():
        channel = _channel("7")
        errors = []
        channel.on("send_error", errors.append)

        await channel.send("cursor", {"x": 1})
        channel._receive(_reply("7", {"reason": "rate_limited"}))
        # Forgotten once answered: a second reply on the ref is ignored.
        channel._receive(_reply("7", {"reason": "rate_limited"}))

        assert errors == [
            {"topic": "room:t", "event": "cursor", "payload": {"x": 1}, "reason": "rate_limited"}
        ]

    asyncio.run(scenario())


def test_sends_are_forgotten_when_the_socket_closes():
    async def scenario():
        channel = _channel("8")
        await channel.send("cursor", {"x": 1})
        channel._socket_closed()
        assert channel._pending_sends == {}

    asyncio.run(scenario())


def test_floor_refusal_is_a_konet_request_error():
    async def scenario():
        channel = _channel("9")
        task = asyncio.create_task(channel.acquire_floor())
        await asyncio.sleep(0)
        channel._receive(_reply("9", {"reason": "floor_held", "holder": "alice"}))

        with pytest.raises(KonetRequestError) as caught:
            await task

        assert caught.value.reason == "floor_held"
        assert caught.value.holder == "alice"
        assert caught.value.event == "konet:floor_acquire"
        # Still a RuntimeError, so code written before the class existed works.
        assert isinstance(caught.value, RuntimeError)
        assert "floor_held" in str(caught.value)

    asyncio.run(scenario())
