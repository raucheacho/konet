import { describe, expectTypeOf, it } from "vitest";
import type { Channel, KonetClient, KonetHistoryMessage, PresenceUser } from "../index.js";

// Checked by `npm run typecheck`: vitest strips types, so nothing here runs the
// SDK. Each @ts-expect-error fails the check if the line below starts compiling.

declare const client: KonetClient;
const never = () => false as boolean;

interface Lobby {
  message: { text: string };
  voice: Uint8Array;
}

describe("event types", () => {
  it("types Konet's own events on any channel", () => {
    if (!never()) return;
    const channel = client.channel("room:t");
    channel.on("konet:floor", ({ holder, since }) => {
      expectTypeOf(holder).toEqualTypeOf<string | null>();
      expectTypeOf(since).toEqualTypeOf<number>();
    });
    channel.on("konet:history", ({ messages }) => {
      expectTypeOf(messages).toEqualTypeOf<KonetHistoryMessage[]>();
    });
    channel.on("presence", (users) => expectTypeOf(users).toEqualTypeOf<PresenceUser[]>());
    channel.on("send_error", ({ reason }) => expectTypeOf(reason).toEqualTypeOf<string>());
    channel.on("binary_error", ({ reason }) => expectTypeOf(reason).toEqualTypeOf<string>());
    channel.on("error", ({ reason }) => expectTypeOf(reason).toEqualTypeOf<string | undefined>());
    client.channel<Lobby>("room:t").on("konet:floor", ({ holder }) => {
      expectTypeOf(holder).toEqualTypeOf<string | null>();
    });
  });

  it("leaves an untyped channel open, as before", () => {
    if (!never()) return;
    const channel: Channel = client.channel("room:t");
    const name: string = "anything";
    channel.on("message", (payload) => expectTypeOf(payload).toEqualTypeOf<unknown>());
    channel.on(name, (payload: unknown) => payload);
    channel.on("presence", (payload: unknown) => payload);
    channel.on("voice", (data: Uint8Array, sender?: string) => [data, sender]);
    channel.on("message", ({ text }: { text: string }) => text);
    channel.send("message");
    channel.send(name, { text: "hi" }, (error) => error.reason);
    channel.sendBinary(name, new Uint8Array());
  });

  it("checks the events a channel declares", () => {
    if (!never()) return;
    const channel = client.channel<Lobby>("room:t");
    channel.on("message", ({ text }) => expectTypeOf(text).toEqualTypeOf<string>());
    channel.on("voice", (data, sender) => {
      expectTypeOf(data).toEqualTypeOf<Uint8Array>();
      expectTypeOf(sender).toEqualTypeOf<string | undefined>();
    });
    channel.send("message", { text: "hi" }, (error) => error.reason);
    channel.sendBinary("voice", new Uint8Array());

    // @ts-expect-error a misspelt event
    channel.on("mesage", () => {});
    // @ts-expect-error a misspelt event
    channel.send("mesage", { text: "hi" });
    // @ts-expect-error the wrong payload
    channel.send("message", { txt: "hi" });
    // @ts-expect-error a payload is required
    channel.send("message");
    // @ts-expect-error a binary event goes through sendBinary()
    channel.send("voice", new Uint8Array());
    // @ts-expect-error a JSON event goes through send()
    channel.sendBinary("message", new Uint8Array());
  });

  it("keeps an untyped channel usable through ReturnType", () => {
    if (!never()) return;
    const channel: ReturnType<KonetClient["channel"]> = client.channel("room:t");
    channel.send("anything", {});
    channel.sendBinary("audio", new Uint8Array());
    channel.on("konet:floor", ({ holder }) => expectTypeOf(holder).toEqualTypeOf<string | null>());
  });

  it("lets a typed channel go where any channel is accepted", () => {
    if (!never()) return;
    const leave = (channel: Channel<any>) => channel.unsubscribe();
    leave(client.channel<Lobby>("room:t"));
  });
});
