import type { KonetBinaryError, KonetSendError } from "./channel.js";
import type { PresenceEntry } from "./presence.js";

/** One connected user, as listed by the `"presence"` event. */
export type PresenceUser = { id: string } & PresenceEntry;

/** A replayed broadcast. `payload` is whatever its sender put in it. */
export interface KonetHistoryMessage {
  event: string;
  payload: unknown;
  /** ISO 8601, set by the server. */
  timestamp: string;
}

/** The server's reply to a refused join, e.g. `{ reason: "unauthorized" }`. */
export interface KonetChannelError {
  reason?: string;
  [detail: string]: unknown;
}

/** The events Konet itself emits on a channel, typed without declaring anything. */
export interface KonetEvents {
  /** Who holds the floor, or `null` when it is free. `since` is in Unix milliseconds. */
  "konet:floor": { holder: string | null; since: number };
  /**
   * Broadcasts sent while this client was not there, oldest first, when the
   * server keeps history. Pushed once after a join, reconnects included.
   *
   * `recovered: true` means the client was back in time: `messages` is exactly
   * what it missed, to append. Otherwise `messages` is everything the server
   * still has, to replace what is displayed: on a first join, or when too much
   * was missed. Absent from a server that cannot resume, which is the latter.
   */
  "konet:history": { messages: KonetHistoryMessage[]; recovered?: boolean };
  presence: PresenceUser[];
  send_error: KonetSendError;
  binary_error: KonetBinaryError;
  error: KonetChannelError;
}

/** The events of a channel whose own events were not declared: any name, `unknown` payload. */
export type UntypedEvents = Record<string, unknown>;

type IsUntyped<Events> = string extends keyof Events ? true : false;

/** Any event name on an untyped channel, none on a typed one, so a typo is an error. */
export type LooseEvent<Events> = IsUntyped<Events> extends true ? string : never;

/** The declared events carried by `sendBinary()`: those whose payload is a `Uint8Array`. */
export type BinaryEvent<Events> =
  IsUntyped<Events> extends true
    ? string
    : { [K in keyof Events]: Events[K] extends Uint8Array ? K : never }[keyof Events] & string;

/** The declared events carried by `send()`: all the others. */
export type JsonEvent<Events> =
  IsUntyped<Events> extends true
    ? string
    : { [K in keyof Events]: Events[K] extends Uint8Array ? never : K }[keyof Events] & string;
