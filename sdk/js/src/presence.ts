export interface PresenceMeta {
  online_at: number;
  /** Set by the server: identifies one connection of the user. */
  phx_ref?: string;
  room?: string;
  role?: string;
  [key: string]: unknown;
}

export interface PresenceEntry {
  metas: PresenceMeta[];
}

export type PresenceMap = Record<string, PresenceEntry>;

export type PresenceHandler = (
  joins: PresenceMap,
  leaves: PresenceMap,
  current: PresenceMap
) => void;

export class Presence {
  private state: PresenceMap = {};
  private handlers: PresenceHandler[] = [];

  syncState(newState: PresenceMap): void {
    const joins: PresenceMap = {};
    const leaves: PresenceMap = {};

    for (const key of Object.keys(newState)) {
      if (!this.state[key]) {
        joins[key] = newState[key];
      }
    }

    for (const key of Object.keys(this.state)) {
      if (!newState[key]) {
        leaves[key] = this.state[key];
      }
    }

    this.state = { ...newState };
    this.notify(joins, leaves);
  }

  /**
   * Applies a `presence_diff`. A user is keyed by id and has one meta per
   * connection: a join adds metas to an existing entry, and a leave removes
   * only the metas that left (matched by `phx_ref`). The entry goes away with
   * its last meta, so a user connected twice who closes one tab stays listed.
   */
  syncDiff(diff: { joins: PresenceMap; leaves: PresenceMap }): void {
    const joins = diff.joins || {};
    const leaves = diff.leaves || {};

    for (const [key, entry] of Object.entries(joins)) {
      const current = this.state[key];
      if (!current) {
        this.state[key] = { ...entry, metas: [...entry.metas] };
        continue;
      }
      const joinedRefs = new Set(entry.metas.map((m) => m.phx_ref));
      const kept = current.metas.filter((m) => !joinedRefs.has(m.phx_ref));
      this.state[key] = { ...entry, metas: [...kept, ...entry.metas] };
    }

    for (const [key, entry] of Object.entries(leaves)) {
      const current = this.state[key];
      if (!current) continue;
      const leftRefs = new Set(entry.metas.map((m) => m.phx_ref));
      const remaining = current.metas.filter((m) => !leftRefs.has(m.phx_ref));
      if (remaining.length === 0) {
        delete this.state[key];
      } else {
        this.state[key] = { ...current, metas: remaining };
      }
    }

    this.notify(joins, leaves);
  }

  list(): Array<{ id: string } & PresenceEntry> {
    return Object.entries(this.state).map(([id, entry]) => ({ id, ...entry }));
  }

  get(id: string): PresenceEntry | undefined {
    return this.state[id];
  }

  onChange(handler: PresenceHandler): () => void {
    this.handlers.push(handler);
    return () => {
      this.handlers = this.handlers.filter((h) => h !== handler);
    };
  }

  private notify(joins: PresenceMap, leaves: PresenceMap): void {
    for (const h of this.handlers) {
      h(joins, leaves, this.state);
    }
  }
}
