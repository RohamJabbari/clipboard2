import type { Db } from "./db.js";
import type { PushEnvironment, PushSender } from "./apns.js";

// Alerts to a space's other devices when a clip is written (PROTOCOL.md → Push). The server can't
// read the item, so the alert names the device or person only; the item's ciphertext rides along
// (when it fits) for the app's notification extension to open and show a preview on the device.

/** Where an alert comes from; a session can switch each off (`PUT /v1/push-token` → `off`). */
export const PUSH_SOURCES = ["devices", "groups", "contacts"] as const;
export type PushSource = (typeof PUSH_SOURCES)[number];

/** The source of a write, for a recipient: their own other device, a group, or a contact. */
export function pushSource(mine: boolean, spaceKind: string): PushSource {
  return mine ? "devices" : spaceKind === "direct" ? "contacts" : "groups";
}

export interface ItemWrite {
  spaceId: string;
  itemId: string;
  category: string;
  sortAt: number;
  updatedAt: number;
  ciphertext: Buffer;
  writer: { uid: string; sessionId: string };
}

export interface PushNotifier {
  /** A clip was stored that's new to the space, or copied again. Never throws; sends in the background. */
  itemWritten(write: ItemWrite): void;
  /** Waits for what's being sent (tests). */
  settle(): Promise<void>;
  close(): void;
}

interface Alert {
  token: string;
  environment: PushEnvironment;
  body: string;
  source: PushSource;
  thread: string;
  /** The writer's device, or person (another member), for a summary. */
  from: string;
  data: Record<string, unknown>;
  collapseId: string;
}

/** APNs refuses payloads over 4 KB; the ciphertext is left out when it would go over. */
const MAX_PAYLOAD = 4096;

export function pushNotifier(options: {
  pool: Db;
  sender: PushSender;
  log: (message: string, error?: unknown) => void;
  /** Alerts to one device closer together than this are summed up into one. */
  windowMs?: number;
  /** A write whose `sortAt` is older than this isn't news (a device uploading its history). */
  maxAgeMs?: number;
  now?: () => number;
}): PushNotifier {
  const { pool, sender, log } = options;
  const windowMs = options.windowMs ?? 2000;
  const maxAgeMs = options.maxAgeMs ?? 2 * 60_000;
  const now = options.now ?? Date.now;
  /** Per recipient session: alerts held back until its window ends. */
  const batches = new Map<string, { timer: NodeJS.Timeout; held: Alert[] }>();
  const inFlight = new Set<Promise<unknown>>();
  let closed = false;

  const track = <T>(work: Promise<T>) => {
    inFlight.add(work);
    void work.finally(() => inFlight.delete(work));
    return work;
  };

  const deliver = async (alert: Alert, body = alert.body, data: Record<string, unknown> | null = alert.data) => {
    // The app's categories: Copy and Open for one item, Open alone for a summary (which is quiet).
    const aps = {
      alert: { body }, sound: "default", "mutable-content": 1, "content-available": 1, "thread-id": alert.thread,
      category: `c2.${alert.source}${data ? "" : ".open"}`, ...(data ? {} : { "interruption-level": "passive" }),
    };
    let payload: object = data ? { aps, c2: data } : { aps };
    if (data && Buffer.byteLength(JSON.stringify(payload)) > MAX_PAYLOAD) {
      const { x: _dropped, ...rest } = data;
      payload = { aps, c2: rest };
    }
    const result = await sender.send({ token: alert.token, environment: alert.environment, payload, collapseId: data ? alert.collapseId : undefined });
    if (!result.ok) {
      log(`push refused: ${result.status} ${result.reason}`);
      if (result.unregistered) await pool.query("UPDATE sessions SET push_token = NULL, push_env = NULL WHERE push_token = $1", [alert.token]);
    }
  };

  const closeWindow = (sessionId: string) => {
    const batch = batches.get(sessionId);
    if (!batch) return;
    const held = batch.held;
    if (held.length === 0 || closed) {
      batches.delete(sessionId);
      return;
    }
    batch.held = [];
    batch.timer = setTimeout(() => closeWindow(sessionId), windowMs);
    if (held.length === 1) {
      void track(deliver(held[0]!).catch((error) => log("push failed", error)));
      return;
    }
    // A burst: one alert for all of it. The app syncs when it opens (or when woken by this one).
    const last = held.at(-1)!;
    const from = new Set(held.map((a) => a.from));
    const body = from.size === 1 ? `${held.length} new copies from ${last.from}` : `${held.length} new copies`;
    void track(deliver(last, body, null).catch((error) => log("push failed", error)));
  };

  const enqueue = (sessionId: string, alert: Alert) => {
    const batch = batches.get(sessionId);
    if (batch) {
      batch.held.push(alert);
      return;
    }
    batches.set(sessionId, { timer: setTimeout(() => closeWindow(sessionId), windowMs), held: [] });
    void track(deliver(alert).catch((error) => log("push failed", error)));
  };

  const fanOut = async (write: ItemWrite) => {
    const { rows: recipients } = await pool.query<{ id: string; uid: string; push_token: string; push_env: PushEnvironment | null; push_off: string[] }>(
      `SELECT s.id, s.uid, s.push_token, s.push_env, s.push_off FROM sessions s JOIN space_members m ON m.uid = s.uid
       WHERE m.space_id = $1 AND s.push_token IS NOT NULL AND s.id <> $2 AND s.expires_at > now()`,
      [write.spaceId, write.writer.sessionId],
    );
    if (!recipients.length || closed) return;
    const { rows } = await pool.query<{ device_name: string | null; username: string | null; kind: string }>(
      `SELECT (SELECT device_name FROM sessions WHERE id = $1) AS device_name,
              (SELECT username FROM users WHERE uid = $2) AS username,
              (SELECT kind FROM spaces WHERE id = $3) AS kind`,
      [write.writer.sessionId, write.writer.uid, write.spaceId],
    );
    const info = rows[0]!;
    const device = info.device_name?.trim() || "another device";
    const person = info.username ?? "Someone";
    const data = {
      s: write.spaceId,
      i: write.itemId,
      c: write.category,
      u: write.updatedAt,
      a: write.writer.uid,
      d: device,
      ...(info.username ? { n: info.username } : {}),
      x: write.ciphertext.toString("base64"),
    };
    for (const r of recipients) {
      const mine = r.uid === write.writer.uid;
      const source = pushSource(mine, info.kind);
      if (r.push_off.includes(source)) continue;
      const body = mine ? `New copy from ${device}` : info.kind === "direct" ? `${person} sent you a copy` : `${person} shared a copy`;
      enqueue(r.id, {
        token: r.push_token,
        environment: r.push_env ?? "production",
        body,
        source,
        // One thread per source, and one per group (as the apps thread their own).
        thread: source === "groups" ? `groups:${write.spaceId}` : source,
        from: mine ? device : person,
        data,
        collapseId: write.itemId,
      });
    }
  };

  return {
    itemWritten(write) {
      if (closed || (write.category !== "history" && write.category !== "pinned")) return;
      if (write.sortAt < now() - maxAgeMs) return;
      void track(fanOut(write).catch((error) => log("push fan-out failed", error)));
    },
    async settle() {
      while (inFlight.size) await Promise.allSettled([...inFlight]);
    },
    close() {
      closed = true;
      for (const batch of batches.values()) clearTimeout(batch.timer);
      batches.clear();
      sender.close();
    },
  };
}
