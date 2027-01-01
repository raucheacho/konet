import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { KonetClient, reconnectDelay } from "../client.js";
import type { ConnectionStatus } from "../client.js";
import { KonetRequestError } from "../channel.js";
import type { KonetSendError } from "../channel.js";
import { MockWebSocket, replyTo, WireFrame } from "./mock-socket.js";

const TOPIC = "room:team-1:map";

beforeEach(() => {
  vi.useFakeTimers();
  MockWebSocket.reset();
  (globalThis as unknown as { WebSocket: unknown }).WebSocket = MockWebSocket;
});

afterEach(() => {
  vi.useRealTimers();
});

/** Connect, open the socket, and join a channel that the server accepts. */
async function connectAndJoin(topic = TOPIC) {
  const client = new KonetClient("ws://localhost:4000/socket", { token: "kt_test" });
  client.connect();

  const socket = MockWebSocket.last();
  const channel = client.channel(topic);
  const joined = channel.subscribe();

  socket.open();
  const join = socket.lastFrameOf("phx_join")!;
  replyTo(socket, join, "ok");
  await joined;

  return { client, socket, channel, join };
}

describe("join lifecycle", () => {
  it("issues the join once the socket opens, even if subscribe() ran first", async () => {
    const client = new KonetClient("ws://localhost:4000/socket", { token: "kt_test" });
    client.connect();

    const socket = MockWebSocket.last();
    const channel = client.channel(TOPIC);
    const joined = channel.subscribe();

    // Nothing can go out before the handshake completes.
    expect(socket.framesOf("phx_join")).toHaveLength(0);

    socket.open();
    const join = socket.lastFrameOf("phx_join");
    expect(join).toBeDefined();
    expect(join![2]).toBe(TOPIC);

    replyTo(socket, join!, "ok");
    await expect(joined).resolves.toBeUndefined();
  });

  it("rejects the subscribe promise when the server refuses the join", async () => {
    const client = new KonetClient("ws://localhost:4000/socket", { token: "kt_test" });
    client.connect();

    const socket = MockWebSocket.last();
    const joined = client.channel("room:forbidden").subscribe();
    socket.open();

    replyTo(socket, socket.lastFrameOf("phx_join")!, "error", { reason: "unauthorized" });
    await expect(joined).rejects.toThrow(/unauthorized/);
  });
});

// A1 — the regression this suite exists for.
describe("reconnect", () => {
  it("re-joins channels and delivers sends after a dropped connection", async () => {
    const { client, socket, channel, join } = await connectAndJoin();

    socket.drop();
    await vi.advanceTimersByTimeAsync(1_000); // first backoff step

    const socket2 = MockWebSocket.last();
    expect(socket2).not.toBe(socket);

    socket2.open();
    const rejoin = socket2.lastFrameOf("phx_join");
    expect(rejoin, "the channel must be re-joined on the new socket").toBeDefined();
    expect(rejoin![2]).toBe(TOPIC);
    expect(rejoin![1], "the join ref must be fresh").not.toBe(join[1]);

    replyTo(socket2, rejoin!, "ok");

    channel.send("pos", { lat: 48.85, lng: 2.35 });

    const broadcast = socket2.lastFrameOf("broadcast");
    expect(broadcast, "the send must reach the new socket").toBeDefined();
    expect(broadcast![0], "the send must carry the new join ref").toBe(rejoin![1]);
    expect(broadcast![4]).toEqual({ event: "pos", payload: { lat: 48.85, lng: 2.35 } });

    client.disconnect();
  });

  it("fails sends loudly while disconnected instead of writing into the void", async () => {
    const { channel, socket } = await connectAndJoin();

    socket.drop();

    expect(() => channel.send("pos", { lat: 1 })).toThrow(/not joined/);
  });

  it("does not re-join a channel that was explicitly left", async () => {
    const { client, socket, channel } = await connectAndJoin();

    channel.unsubscribe();
    socket.drop();
    await vi.advanceTimersByTimeAsync(1_000);

    const socket2 = MockWebSocket.last();
    socket2.open();

    expect(socket2.framesOf("phx_join")).toHaveLength(0);

    client.disconnect();
  });

  it("re-joins only the channels that are still wanted", async () => {
    const { client, socket } = await connectAndJoin();

    const other = client.channel("room:team-1:ptt");
    const otherJoined = other.subscribe();
    replyTo(socket, socket.lastFrameOf("phx_join")!, "ok");
    await otherJoined;

    other.unsubscribe();
    socket.drop();
    await vi.advanceTimersByTimeAsync(1_000);

    const socket2 = MockWebSocket.last();
    socket2.open();

    const topics = socket2.framesOf("phx_join").map((f) => f[2]);
    expect(topics).toEqual([TOPIC]);

    client.disconnect();
  });

  it("stays closed after disconnect()", async () => {
    const { client, socket } = await connectAndJoin();
    const socketCount = MockWebSocket.instances.length;

    client.disconnect();
    expect(socket.readyState).toBe(MockWebSocket.CLOSED);

    await vi.advanceTimersByTimeAsync(60_000);
    expect(MockWebSocket.instances).toHaveLength(socketCount);
  });
});

// A2 — a refused broadcast must be observable.
describe("send errors", () => {
  it("routes a rate_limited reply to the send callback and the channel", async () => {
    const { client, socket, channel } = await connectAndJoin();

    const seen: KonetSendError[] = [];
    channel.on("send_error", (e) => seen.push(e as KonetSendError));

    const onError = vi.fn();
    channel.send("audio", { seq: 1 }, onError);

    const sent = socket.lastFrameOf("broadcast")!;
    replyTo(socket, sent, "error", { reason: "rate_limited" });

    expect(onError).toHaveBeenCalledTimes(1);
    expect(onError.mock.calls[0][0]).toMatchObject({
      topic: TOPIC,
      event: "audio",
      payload: { seq: 1 },
      reason: "rate_limited",
    });
    expect(seen).toHaveLength(1);

    client.disconnect();
  });

  it("stops tracking a send that the server never refuses", async () => {
    const { client, socket, channel } = await connectAndJoin();

    const onError = vi.fn();
    channel.send("pos", { lat: 1 }, onError);
    const sent = socket.lastFrameOf("broadcast")!;

    // Konet stays silent on success; the tracker must not leak.
    await vi.advanceTimersByTimeAsync(11_000);
    replyTo(socket, sent, "error", { reason: "rate_limited" });

    expect(onError).not.toHaveBeenCalled();

    client.disconnect();
  });
});

// A3 — timers are not a clock.
describe("heartbeat", () => {
  it("pings on schedule and clears the probe when the server answers", async () => {
    const { client, socket } = await connectAndJoin();

    await vi.advanceTimersByTimeAsync(30_000);
    const beat = socket.lastFrameOf("heartbeat");
    expect(beat).toBeDefined();

    socket.serverSend([null, beat![1], "phoenix", "phx_reply", { status: "ok", response: {} }]);

    // The unanswered-probe deadline must not fire now that we got a reply.
    await vi.advanceTimersByTimeAsync(10_000);
    expect(MockWebSocket.last()).toBe(socket);

    client.disconnect();
  });

  it("reconnects when a probe goes unanswered", async () => {
    const { client, socket } = await connectAndJoin();
    socket.goSilent();

    await vi.advanceTimersByTimeAsync(30_000); // probe sent
    await vi.advanceTimersByTimeAsync(10_000); // deadline expires
    await vi.advanceTimersByTimeAsync(1_000); // backoff

    const socket2 = MockWebSocket.last();
    expect(socket2).not.toBe(socket);

    socket2.open();
    expect(socket2.lastFrameOf("phx_join")).toBeDefined();

    client.disconnect();
  });

  it("detects a suspended interval from elapsed wall-clock time", async () => {
    const { client, socket } = await connectAndJoin();
    socket.goSilent();

    // The host froze our timers for five minutes — well past the server's 45s
    // socket timeout — then let one tick through.
    vi.setSystemTime(Date.now() + 300_000);
    await vi.advanceTimersByTimeAsync(30_000);

    // The late tick probes instead of trusting the schedule.
    expect(socket.lastFrameOf("heartbeat")).toBeDefined();

    await vi.advanceTimersByTimeAsync(10_000); // probe deadline
    await vi.advanceTimersByTimeAsync(1_000); // backoff
    expect(MockWebSocket.last()).not.toBe(socket);

    client.disconnect();
  });
});

// The hook the React Native SDK builds on.
describe("checkConnection", () => {
  it("reconnects immediately when a probe was already outstanding", async () => {
    const { client, socket } = await connectAndJoin();
    socket.goSilent();

    await vi.advanceTimersByTimeAsync(30_000); // probe sent, unanswered
    client.checkConnection();

    expect(socket.readyState).toBe(MockWebSocket.CLOSED);

    await vi.advanceTimersByTimeAsync(1_000);
    expect(MockWebSocket.last()).not.toBe(socket);

    client.disconnect();
  });

  it("probes a connection that still looks healthy", async () => {
    const { client, socket } = await connectAndJoin();

    client.checkConnection();
    expect(socket.lastFrameOf("heartbeat")).toBeDefined();

    client.disconnect();
  });

  it("revives a client that exhausted its reconnect attempts", async () => {
    const client = new KonetClient("ws://localhost:4000/socket", {
      token: "kt_test",
      maxReconnectAttempts: 1,
    });
    client.connect();

    const socket = MockWebSocket.last();
    socket.open();
    socket.drop();

    await vi.advanceTimersByTimeAsync(1_000);
    MockWebSocket.last().drop(); // second attempt fails; budget exhausted
    await vi.advanceTimersByTimeAsync(60_000);

    const stalled = MockWebSocket.instances.length;
    client.checkConnection();

    expect(MockWebSocket.instances.length).toBe(stalled + 1);

    client.disconnect();
  });

  it("does nothing after an explicit disconnect", async () => {
    const { client } = await connectAndJoin();
    client.disconnect();

    const socketCount = MockWebSocket.instances.length;
    client.checkConnection();

    expect(MockWebSocket.instances).toHaveLength(socketCount);
  });
});

describe("presence", () => {
  it("resyncs presence after a reconnect", async () => {
    const { client, socket, channel } = await connectAndJoin();

    socket.serverSend([null, null, TOPIC, "presence_state", {
      alice: { metas: [{ online_at: 1 }] },
    }] as WireFrame);
    expect(channel.getPresence().list()).toHaveLength(1);

    socket.drop();
    await vi.advanceTimersByTimeAsync(1_000);

    const socket2 = MockWebSocket.last();
    socket2.open();
    replyTo(socket2, socket2.lastFrameOf("phx_join")!, "ok");

    socket2.serverSend([null, null, TOPIC, "presence_state", {
      bob: { metas: [{ online_at: 2 }] },
    }] as WireFrame);

    expect(channel.getPresence().list().map((e) => e.id)).toEqual(["bob"]);

    client.disconnect();
  });

  it("keeps a user listed while one of their connections remains", async () => {
    const { client, socket, channel } = await connectAndJoin();

    socket.serverSend([null, null, TOPIC, "presence_state", {
      alice: { metas: [{ online_at: 1, phx_ref: "a1" }] },
    }] as WireFrame);
    // Alice opens a second tab: the diff carries only the new meta.
    socket.serverSend([null, null, TOPIC, "presence_diff", {
      joins: { alice: { metas: [{ online_at: 2, phx_ref: "a2" }] } },
      leaves: {},
    }] as WireFrame);
    expect(channel.getPresence().get("alice")?.metas.map((m) => m.phx_ref)).toEqual(["a1", "a2"]);

    // She closes the first tab.
    socket.serverSend([null, null, TOPIC, "presence_diff", {
      joins: {},
      leaves: { alice: { metas: [{ online_at: 1, phx_ref: "a1" }] } },
    }] as WireFrame);
    expect(channel.getPresence().get("alice")?.metas.map((m) => m.phx_ref)).toEqual(["a2"]);

    // And the second one.
    socket.serverSend([null, null, TOPIC, "presence_diff", {
      joins: {},
      leaves: { alice: { metas: [{ online_at: 2, phx_ref: "a2" }] } },
    }] as WireFrame);
    expect(channel.getPresence().list()).toHaveLength(0);

    client.disconnect();
  });
});

describe("publish right", () => {
  it("is unknown with a server that does not report it, not refused", async () => {
    const { channel } = await connectAndJoin();
    expect(channel.canPublish).toBeNull();
  });

  it("follows the join reply, and is forgotten when the socket drops", async () => {
    const client = new KonetClient("ws://localhost:4000/socket", { token: "kt_test" });
    client.connect();
    const socket = MockWebSocket.last();
    const channel = client.channel("room:news");
    const joined = channel.subscribe();
    expect(channel.canPublish).toBeNull();

    socket.open();
    replyTo(socket, socket.lastFrameOf("phx_join")!, "ok", { can_publish: false });
    await joined;
    expect(channel.canPublish).toBe(false);

    socket.drop();
    expect(channel.canPublish).toBeNull();
    await vi.advanceTimersByTimeAsync(1_000);
    const socket2 = MockWebSocket.last();
    socket2.open();
    replyTo(socket2, socket2.lastFrameOf("phx_join")!, "ok", { can_publish: true });
    await vi.advanceTimersByTimeAsync(0);
    expect(channel.canPublish).toBe(true);

    client.disconnect();
  });
});

describe("binary mode", () => {
  it("leaves the join payload empty by default and reads an old server as exclusive", async () => {
    const { channel, join } = await connectAndJoin();

    // Unchanged on the wire for every existing push-to-talk client.
    expect(join[4]).toEqual({ recover: null });
    // A server older than the mode replies `{}`; it only ever did exclusive.
    expect(channel.binaryMode).toBe("exclusive");
  });

  it("asks for multiplex on every join, reconnects included", async () => {
    const client = new KonetClient("ws://localhost:4000/socket", { token: "kt_test" });
    client.connect();
    const socket = MockWebSocket.last();
    const channel = client.channel("room:call-1", { binaryMode: "multiplex" });
    const joined = channel.subscribe();

    socket.open();
    const join = socket.lastFrameOf("phx_join")!;
    expect(join[4]).toEqual({ recover: null, binary_mode: "multiplex" });
    replyTo(socket, join, "ok", { binary_mode: "multiplex" });
    await joined;
    expect(channel.binaryMode).toBe("multiplex");

    // The server forgets a topic's mode once it empties, so a rejoin that
    // dropped the parameter would come back exclusive — or be refused.
    socket.drop();
    expect(channel.binaryMode).toBeNull();
    await vi.advanceTimersByTimeAsync(1_000);
    const socket2 = MockWebSocket.last();
    socket2.open();
    expect(socket2.lastFrameOf("phx_join")![4]).toEqual({
      recover: null,
      binary_mode: "multiplex",
    });

    client.disconnect();
  });

  it("surfaces a mode mismatch as a refused join", async () => {
    const client = new KonetClient("ws://localhost:4000/socket", { token: "kt_test" });
    client.connect();
    const socket = MockWebSocket.last();
    const joined = client.channel("room:walkie").subscribe();
    socket.open();

    replyTo(socket, socket.lastFrameOf("phx_join")!, "error", {
      reason: "binary_mode_mismatch",
      binary_mode: "multiplex",
    });
    await expect(joined).rejects.toThrow(/binary_mode_mismatch/);
  });

  it("hands a multiplex frame to its handler with the sender split off", async () => {
    const client = new KonetClient("ws://localhost:4000/socket", { token: "kt_test" });
    client.connect();
    const socket = MockWebSocket.last();
    const channel = client.channel("room:call-3", { binaryMode: "multiplex" });
    const joined = channel.subscribe();
    socket.open();
    replyTo(socket, socket.lastFrameOf("phx_join")!, "ok", { binary_mode: "multiplex" });
    await joined;

    const heard: Array<[number[], string | undefined]> = [];
    channel.on("a", (data, sender) => heard.push([Array.from(data as Uint8Array), sender]));

    const stamped = (id: string, ...data: number[]) => {
      const bytes = new TextEncoder().encode(id);
      return new Uint8Array([bytes.length, ...bytes, ...data]);
    };
    socket.serverBroadcastBinary("room:call-3", "a", stamped("alice", 1, 2));
    socket.serverBroadcastBinary("room:call-3", "a", stamped("bob", 1, 2));
    // Too short for its own prefix: dropped, not delivered half-parsed.
    socket.serverBroadcastBinary("room:call-3", "a", new Uint8Array([9]));

    expect(heard).toEqual([
      [[1, 2], "alice"],
      [[1, 2], "bob"],
    ]);
    client.disconnect();
  });

  it("leaves an exclusive frame untouched, with no sender", async () => {
    const { client, socket, channel } = await connectAndJoin();

    const heard: Array<[number[], string | undefined]> = [];
    channel.on("a", (data, sender) => heard.push([Array.from(data as Uint8Array), sender]));
    socket.serverBroadcastBinary(TOPIC, "a", new Uint8Array([5, 1, 2]));

    // The leading 5 is data here, not a length: exclusive frames have no prefix.
    expect(heard).toEqual([[[5, 1, 2], undefined]]);
    client.disconnect();
  });

  it("refuses to hand back an existing channel under a different mode", () => {
    const client = new KonetClient("ws://localhost:4000/socket", { token: "kt_test" });
    const channel = client.channel("room:call-2", { binaryMode: "multiplex" });

    expect(client.channel("room:call-2")).toBe(channel);
    expect(client.channel("room:call-2", { binaryMode: "multiplex" })).toBe(channel);
    expect(() => client.channel("room:call-2", { binaryMode: "exclusive" })).toThrow(/multiplex/);
  });
});

describe("reconnect backoff", () => {
  it("keeps half of each step fixed and jitters the other half", () => {
    // Without jitter every client dropped by a restart came back in lockstep.
    expect(reconnectDelay(1_000, 0, () => 0)).toBe(500);
    expect(reconnectDelay(1_000, 0, () => 1)).toBe(1_000);
    expect(reconnectDelay(1_000, 2, () => 0.5)).toBe(3_000);
  });

  it("never exceeds the 30 s ceiling", () => {
    expect(reconnectDelay(1_000, 20, () => 1)).toBe(30_000);
    expect(reconnectDelay(1_000, 20, () => 0)).toBe(15_000);
  });

  it("spreads clients that dropped at the same moment", () => {
    const delays = new Set(Array.from({ length: 20 }, () => reconnectDelay(1_000, 3)));
    expect(delays.size).toBeGreaterThan(1);
  });
});

describe("connection status", () => {
  it("reports each step, including giving up", async () => {
    const client = new KonetClient("ws://localhost:4000/socket", {
      token: "kt_test",
      maxReconnectAttempts: 1,
    });
    const seen: ConnectionStatus[] = [];
    client.onStatus((status) => seen.push(status));

    client.connect();
    MockWebSocket.last().open();
    MockWebSocket.last().drop();
    await vi.advanceTimersByTimeAsync(1_000);
    MockWebSocket.last().drop(); // the only retry fails too

    expect(seen.map((s) => s.state)).toEqual([
      "connecting",
      "connected",
      "reconnecting",
      "connecting",
      "failed",
    ]);
    const retry = seen[2] as Extract<ConnectionStatus, { state: "reconnecting" }>;
    expect(retry.attempt).toBe(1);
    expect(retry.delayMs).toBeGreaterThanOrEqual(500);
    expect(retry.delayMs).toBeLessThanOrEqual(1_000);
  });

  it("reports an explicit disconnect, once, and stops reporting when removed", async () => {
    const client = new KonetClient("ws://localhost:4000/socket", { token: "kt_test" });
    const seen: string[] = [];
    const off = client.onStatus((status) => seen.push(status.state));

    client.connect();
    MockWebSocket.last().open();
    client.disconnect();
    client.disconnect();
    expect(seen).toEqual(["connecting", "connected", "disconnected"]);

    off();
    client.connect();
    expect(seen).toHaveLength(3);
    client.disconnect();
  });

  it("does not let a failing handler break the connection", async () => {
    const client = new KonetClient("ws://localhost:4000/socket", { token: "kt_test" });
    client.onStatus(() => {
      throw new Error("ui bug");
    });

    client.connect();
    MockWebSocket.last().open();
    expect(client.connected).toBe(true);
    client.disconnect();
  });
});

describe("binary refusals", () => {
  // Binary pushes carry no tracked ref, so a refusal used to be dropped
  // silently: lost audio with no way to know why.
  it("sends binary frames with a recognisable ref", async () => {
    const { client, socket, channel } = await connectAndJoin();
    channel.sendBinary("a", new Uint8Array([1]));

    const bytes = new Uint8Array(socket.sentBinary[0]!);
    const ref = new TextDecoder().decode(bytes.subarray(5 + bytes[1]!, 5 + bytes[1]! + bytes[2]!));
    expect(ref.startsWith("b")).toBe(true);
    client.disconnect();
  });

  it("reports a refusal as binary_error, once per reason per second", async () => {
    const { client, socket, channel } = await connectAndJoin();
    const errors: unknown[] = [];
    channel.on("binary_error", (e) => errors.push(e));

    const refuse = (ref: string, reason: string) =>
      socket.serverSend(["1", ref, TOPIC, "phx_reply", { status: "error", response: { reason } }]);

    refuse("b10", "floor_required");
    refuse("b11", "floor_required"); // same second: folded into the first
    refuse("b12", "rate_limited"); // another reason: reported
    expect(errors).toEqual([
      { topic: TOPIC, reason: "floor_required" },
      { topic: TOPIC, reason: "rate_limited" },
    ]);

    vi.advanceTimersByTime(1_000);
    refuse("b13", "floor_required");
    expect(errors).toHaveLength(3);

    // A late reply to a text send is not a binary refusal.
    socket.serverSend(["1", "14", TOPIC, "phx_reply", { status: "error", response: { reason: "x" } }]);
    expect(errors).toHaveLength(3);
    client.disconnect();
  });
});

describe("floor refusals", () => {
  it("names the holder, and keeps the reason as the message", async () => {
    const { client, socket, channel } = await connectAndJoin();

    const pending = channel.acquireFloor();
    const push = socket.lastFrameOf("konet:floor_acquire")!;
    replyTo(socket, push, "error", { reason: "floor_held", holder: "alice" });

    const error = (await pending.catch((e) => e)) as KonetRequestError;
    expect(error).toBeInstanceOf(KonetRequestError);
    expect(error).toBeInstanceOf(Error);
    // Unchanged, so code that compares or displays the message keeps working.
    expect(error.message).toBe("floor_held");
    expect(error.reason).toBe("floor_held");
    expect(error.holder).toBe("alice");
    client.disconnect();
  });

  it("leaves holder unset when the refusal names nobody", async () => {
    const { client, socket, channel } = await connectAndJoin();

    const pending = channel.releaseFloor();
    replyTo(socket, socket.lastFrameOf("konet:floor_release")!, "error", { reason: "not_holder" });

    const error = (await pending.catch((e) => e)) as KonetRequestError;
    expect(error.reason).toBe("not_holder");
    expect(error.holder).toBeUndefined();
    client.disconnect();
  });
});

describe("recovery", () => {
  const kept = (position: string, n: number): WireFrame => [null, position, TOPIC, "m", { n }];
  const entry = (n: number) => ({ event: "m", payload: { n }, timestamp: "2027-01-01T00:00:00Z" });

  /** Join a server that keeps history, with everything the application receives in `got`. */
  async function joinWithHistory(replay: object) {
    const client = new KonetClient("ws://localhost:4000/socket", { token: "kt_test" });
    client.connect();
    const channel = client.channel<{ m: { n: number } }>(TOPIC);
    const got: unknown[] = [];
    channel.on("m", ({ n }) => got.push(n));
    channel.on("konet:history", ({ messages, recovered }) =>
      got.push({ recovered, messages: messages.map((m) => (m.payload as { n: number }).n) })
    );
    void channel.subscribe();
    MockWebSocket.last().open();
    answerJoin(replay);
    return { client, channel, got };
  }

  const asked = () => MockWebSocket.last().lastFrameOf("phx_join")![4];

  function answerJoin(replay: object, ...live: WireFrame[]) {
    const socket = MockWebSocket.last();
    const join = socket.lastFrameOf("phx_join")!;
    replyTo(socket, join, "ok", { replay: true });
    live.forEach((frame) => socket.serverSend(frame));
    socket.serverSend([join[0], null, TOPIC, "konet:history", replay]);
  }

  function reconnect() {
    MockWebSocket.last().drop();
    vi.advanceTimersByTime(1_000);
    MockWebSocket.last().open();
  }

  it("resumes after the last message it delivered", async () => {
    const { client, got } = await joinWithHistory({
      messages: [entry(1)],
      position: "e:1",
      recovered: false,
    });
    MockWebSocket.last().serverSend(kept("e:2", 2));

    reconnect();
    expect(asked()).toEqual({ recover: "e:2" });
    answerJoin({ messages: [entry(3), entry(4)], position: "e:4", recovered: true });

    expect(got).toEqual([
      { recovered: false, messages: [1] },
      2,
      { recovered: true, messages: [3, 4] },
    ]);
    client.disconnect();
  });

  it("holds live messages back until the replay, and drops those it contained", async () => {
    const { client, got } = await joinWithHistory({ messages: [], position: "e:0", recovered: false });

    reconnect();
    answerJoin(
      { messages: [entry(1), entry(2)], position: "e:2", recovered: true },
      kept("e:2", 2),
      kept("e:3", 3)
    );
    expect(got).toEqual([{ recovered: true, messages: [1, 2] }, 3]);

    reconnect();
    expect(asked()).toEqual({ recover: "e:3" });
    client.disconnect();
  });

  it("is silent when nothing was missed, and speaks when something was lost", async () => {
    const { client, got } = await joinWithHistory({ messages: [], position: "e:5", recovered: false });
    expect(got).toEqual([]);

    reconnect();
    answerJoin({ messages: [], position: "e:5", recovered: true });
    expect(got).toEqual([]);

    reconnect();
    answerJoin({ messages: [], position: "f:0", recovered: false });
    expect(got).toEqual([{ recovered: false, messages: [] }]);
    client.disconnect();
  });

  it("starts afresh after unsubscribe()", async () => {
    const { client, channel } = await joinWithHistory({ messages: [], position: "e:5", recovered: false });
    channel.unsubscribe();
    void channel.subscribe();
    expect(asked()).toEqual({ recover: null });
    client.disconnect();
  });

  it("does not take a broadcast named konet:history for the server's", async () => {
    const { client } = await joinWithHistory({ messages: [], position: "e:5", recovered: false });
    const forged = { messages: [], position: "e:99", recovered: true };
    MockWebSocket.last().serverSend([null, "e:6", TOPIC, "konet:history", forged]);
    reconnect();
    expect(asked()).toEqual({ recover: "e:6" });
    client.disconnect();
  });
});
