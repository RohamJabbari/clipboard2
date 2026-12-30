import { createHash } from "node:crypto";
import Fastify, { type FastifyInstance, type FastifyRequest } from "fastify";
import { z } from "zod";
import type pg from "pg";
import type { Db } from "./db.js";
import { tx } from "./db.js";
import type { Limits } from "./config.js";
import type { BlobStorage, Mailer } from "./services.js";
import type { Features } from "./config.js";
import { decryptEmail, emailIndex, encryptEmail, type ServerKeys } from "./keys.js";
import type { GoogleVerifier } from "./google.js";
import { registerPasswordless, type Geo, sessionJson, SESSION_COLUMNS, INDEFINITE_YEARS, SECURITY_REVISION } from "./passwordless.js";
import { RateLimiter, Semaphore } from "./rateLimit.js";
import { localChanges, type ChangeFeed } from "./changes.js";
import type { PushSender } from "./apns.js";
import { PUSH_SOURCES, pushNotifier } from "./push.js";
import { isPublicShareOpen, registerShares } from "./shares.js";
import { registerOrigin, type OriginVerifier } from "./origin.js";
import {
  burnScrypt,
  FAKE_KDF_ITERATIONS,
  fakeSalt,
  hashAuthKey,
  issueSignupCode,
  newSessionToken,
  normalizeSignupCode,
  preloginKey,
  rateKey,
  SESSION_DAYS,
  signupCodeHash,
  tokenHash,
  verifyAuthKey,
} from "./auth.js";

export interface Caller {
  uid: string;
  tokenHash: Buffer;
  /** The session's public id. */
  sessionId: string;
  /** `password` (logged in with a password) or `device` (passwordless device session). */
  sessionKind: string;
}

export interface Deps {
  pool: Db;
  storage: BlobStorage;
  limits: Limits;
  logger?: boolean;
  /** Where log lines go when logging (tests); stdout otherwise. */
  logStream?: { write(line: string): void };
  /** From SERVER_SECRET: email index/encryption and the recovery escrow key. */
  keys: ServerKeys;
  features?: Partial<Features>;
  /** Continue with Google; without it Google ID tokens are refused. */
  google?: GoogleVerifier;
  /** Sign in with Origin (introspection with the client secret); without it Origin tokens are refused. */
  origin?: OriginVerifier;
  /** Sends email (codes). None yet: the email features stay off without it. */
  mailer?: Mailer;
  /** Approximate location of a request; null when unknown. Defaults to trusted LB headers when `features.geoHeaders`. */
  geo?: (request: FastifyRequest) => Geo | null;
  /** Wakes heads requests waiting for a change; one process only when not given. */
  changes?: ChangeFeed;
  /** APNs: alerts a space's other iOS devices when a clip is written. None: no push. */
  push?: PushSender;
  /** Push grouping, for tests: alerts to one device within this many ms are summed up. */
  pushWindowMs?: number;
  /** Proxies in front of the server whose X-Forwarded-For entries are believed (TRUST_PROXY). Default 1. */
  trustProxyHops?: number;
}

declare module "fastify" {
  interface FastifyRequest {
    caller: Caller;
  }
}

export class ApiError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    message: string,
    readonly extra: Record<string, unknown> = {},
  ) {
    super(message);
  }
}

const notFound = () => new ApiError(404, "not_found", "Not found");
const usernameTaken = () => new ApiError(409, "username_taken", "That username is taken");
/** The unique index on lower(username) fired (a race past the explicit check). */
const isUsernameConflict = (error: { code?: string; constraint?: string }) => error.code === "23505" && error.constraint === "users_username";
const forbidden = (message = "Not allowed") => new ApiError(403, "forbidden", message);
const inviteInvalid = () => new ApiError(403, "invite_invalid", "That invite code is unknown, used or expired");
const groupFull = (message: string) => new ApiError(413, "quota_exceeded", message, { scope: "group" });
const serverFull = () => new ApiError(413, "quota_exceeded", "The sync server is full", { scope: "server" });
/** sortAt/updatedAt this far ahead of the server clock are refused, so nobody can plant an item that stays "newest" for good. */
const MAX_CLOCK_SKEW_MS = 10 * 60 * 1000;

// MARK: Schemas

const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/, "lowercase UUID");
const b64 = (maxBytes: number) =>
  z
    .string()
    .regex(/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/, "base64")
    .transform((s) => Buffer.from(s, "base64"))
    .refine((b) => b.length <= maxBytes, `at most ${maxBytes} bytes`);
const millis = z.number().int().nonnegative().max(8.64e15);
const category = z.enum(["history", "pinned", "snippet", "secret", "folder", "otp", "origin"]);
const kdf = z.object({ salt: b64(64).refine((b) => b.length >= 16, "salt too short"), iterations: z.number().int().min(100_000).max(10_000_000) });
const sealed = b64(4096);
const publicKey = b64(65).refine((b) => b.length === 65 && b[0] === 0x04, "X9.63 uncompressed P-256 key");

const email = z.string().trim().toLowerCase().pipe(z.email().max(320));
const authKey = b64(32).refine((b) => b.length === 32, "32-byte authKey");
const deviceName = z.string().max(100).optional();
/** 3–24 Unicode letters, digits, `_`, `.` or `-`, starting with a letter or digit. NFC so look-alikes can't dodge uniqueness. */
const username = z
  .string()
  .trim()
  .transform((s) => s.normalize("NFC"))
  .pipe(z.string().regex(/^[\p{L}\p{Nd}][\p{L}\p{Nd}_.-]{2,23}$/u, "3–24 letters, digits, _ . or -, starting with a letter or digit"));
const inviteId = z.string().regex(/^[0-9a-f]{64}$/, "64 hex chars");
const preloginBody = z.object({ email });
const signupBody = z.object({
  email,
  username: username.optional(),
  signupCode: z.string().max(64).optional(),
  groupInviteId: inviteId.optional(),
  authKey,
  kdf,
  uid: uuid,
  wrappedAccountKey: sealed,
  publicKey,
  wrappedPrivateKey: sealed,
  personalSpace: z.object({ id: uuid, wrappedKey: sealed }),
  deviceName,
});
const platform = z.string().trim().max(20).optional();
const loginBody = z.object({ email, authKey, deviceName, platform });
const passwordBody = z.object({ authKey, newAuthKey: authKey, kdf, wrappedAccountKey: sealed });
const deleteAccountBody = z.object({ authKey: authKey.optional(), confirm: z.string().max(100).optional() });
const usernameBody = z.object({ username });
const groupBody = z.object({ id: uuid, encryptedName: sealed, wrappedKey: sealed });
const renameBody = z.object({ encryptedName: sealed });
const inviteBody = z.object({ inviteId, sealedKey: sealed });
const acceptBody = z.object({ wrappedKey: sealed });
const contactRequestBody = z.object({ username, spaceId: uuid, wrappedKey: sealed, recipientWrappedKey: sealed });
const contactInviteBody = z.object({ spaceId: uuid, wrappedKey: sealed, inviteId, sealedKey: sealed });
const authenticatorBody = z.object({ id: uuid, wrappedKey: sealed });
/** A day of codes is ~30 KB of JSON at 30 s; 128 KiB fits 8 digits at a 15 s period (~63 KB) twice over. */
const codesBody = z.object({ codesUntil: millis, sealedCodes: b64(128 * 1024).refine((b) => b.length > 0, "empty") });
const transferBody = z.object({ uid: uuid, wrappedKey: sealed });
const memberAccessBody = z
  .object({ canSend: z.boolean().optional(), canSeeSecrets: z.boolean().optional() })
  .refine((b) => b.canSend !== undefined || b.canSeeSecrets !== undefined, "canSend or canSeeSecrets");
/** Batches cover 24 h from the current step; an hour of slack for clocks and slow uploads. */
const MAX_CODES_AHEAD_MS = 25 * 60 * 60 * 1000;
/**
 * `include` is a comma-separated list: `direct` adds contacts, `authenticator` adds authenticators.
 * Older clients don't ask, since they'd show them as unnamed groups.
 */
const spacesQuery = z.object({ include: z.string().max(100).optional() });
const changesQuery = z.object({
  since: z.coerce.number().int().nonnegative().default(0),
  limit: z.coerce.number().int().min(1).max(500).default(500),
  /** `1` while the client walks the whole space from 0 after a reset: purged tombstones don't matter then. */
  full: z.literal("1").optional(),
});
const blobBody = z.object({ id: uuid, size: z.number().int().positive(), ifGenerationMatch: z.boolean().optional() });
const deleteQuery = z.object({ updatedAt: z.coerce.number().int().nonnegative() });

/** The account that signs in with a password at this address: its own, or one a verified claim took it from. */
const PASSWORD_USER_BY_EMAIL = `SELECT * FROM users WHERE (email_index = $1 OR email_released_index = $1) AND auth_hash IS NOT NULL
  ORDER BY (email_index = $1) DESC NULLS LAST LIMIT 1`;

interface UserRow {
  uid: string;
  email: string | null;
  email_enc: Buffer | null;
  email_index: Buffer | null;
  email_verified: boolean;
  username: string | null;
  kdf_salt: Buffer | null;
  kdf_iterations: number | null;
  wrapped_account_key: Buffer | null;
  public_key: Buffer;
  wrapped_private_key: Buffer;
  personal_space_id: string;
  identity_sub: string | null;
}

interface SessionOptions {
  kind?: "password" | "device";
  platform?: string | null;
  devicePublicKey?: Buffer | null;
  /** Device sessions: the window in ms, or null for indefinitely. */
  windowMs?: number | null;
  geo?: Geo | null;
}

// MARK: Row mapping

interface ItemRow {
  id: string;
  category: string;
  seq: number;
  sort_at: number;
  updated_at: number;
  deleted: string | null;
  ciphertext: Buffer | null;
  blob_ids: string[];
  size: number;
  author_uid: string | null;
}

const itemJson = (r: ItemRow) => ({
  id: r.id,
  category: r.category,
  seq: r.seq,
  sortAt: r.sort_at,
  updatedAt: r.updated_at,
  deleted: r.deleted,
  ciphertext: r.ciphertext ? r.ciphertext.toString("base64") : null,
  blobIds: r.blob_ids,
  authorUid: r.author_uid,
});

const ITEM_COLUMNS = "id, category, seq, sort_at, updated_at, deleted, ciphertext, blob_ids, size, author_uid";

const blobPath = (spaceId: string, blobId: string) => `${spaceId}/${blobId}`;

// MARK: Queries

type Queryable = Pick<pg.PoolClient, "query">;

/**
 * With `lock`, takes the space row exclusively for the rest of the transaction. Every item write does
 * this before its first nextval('item_seq'), so within a space seq order is commit order and a
 * `/changes` cursor can never pass a seq that commits later. NO KEY UPDATE rather than UPDATE so
 * FK checks (blob and member inserts) aren't blocked by it.
 */
interface Membership {
  role: string;
  kind: string;
  can_send: boolean;
  can_see_secrets: boolean;
}

async function roleIn(db: Queryable, spaceId: string, uid: string, lock = false): Promise<Membership | null> {
  const { rows } = await db.query<Membership>(
    `SELECT m.role, s.kind, m.can_send, m.can_see_secrets FROM space_members m JOIN spaces s ON s.id = m.space_id
     WHERE m.space_id = $1 AND m.uid = $2${lock ? " FOR NO KEY UPDATE OF s" : ""}`,
    [spaceId, uid],
  );
  return rows[0] ?? null;
}

async function requireMember(db: Queryable, spaceId: string, uid: string, lock = false) {
  const membership = await roleIn(db, spaceId, uid, lock);
  // Non-members get 404 so space ids don't leak.
  if (!membership) throw notFound();
  return membership;
}

async function requireGroupOwner(db: Queryable, spaceId: string, uid: string) {
  const membership = await requireMember(db, spaceId, uid);
  if (membership.kind !== "group") throw notFound();
  if (membership.role !== "owner") throw forbidden("Only the group owner can do that");
}

/** A direct space takes writes only once both people are in it: nothing is sent to a pending request or an unused code. */
async function requireContactEstablished(db: Queryable, spaceId: string, membership: { kind: string }) {
  if (membership.kind !== "direct") return;
  const { rows } = await db.query<{ n: number }>("SELECT count(*)::int AS n FROM space_members WHERE space_id = $1", [spaceId]);
  if ((rows[0]?.n ?? 0) < 2) throw forbidden("They haven't accepted yet");
}

const contactExists = () => new ApiError(409, "conflict", "You're already contacts, or a request between you is pending");

/** Locks both people's user rows, in uid order so two requests in opposite directions can't deadlock. */
async function lockUsers(db: Queryable, uids: string[]) {
  await db.query("SELECT 1 FROM users WHERE uid = ANY($1::text[]) ORDER BY uid FOR UPDATE", [uids]);
}

/** True if these two already share a direct space, pending or accepted. */
async function pairTaken(db: Queryable, a: string, b: string): Promise<boolean> {
  const [low, high] = orderedPair(a, b);
  const { rowCount } = await db.query("SELECT 1 FROM direct_pairs WHERE uid_low = $1 AND uid_high = $2", [low, high]);
  return Boolean(rowCount);
}

/** Maps unique-index hits from creating a direct space: the pair (a race past pairTaken) or a taken id. */
const pairConflict = (error: { code?: string; constraint?: string }): never => {
  if (error.code === "23505" && error.constraint === "direct_pairs_pair") throw contactExists();
  if (error.code === "23505") throw new ApiError(409, "conflict", "That id is already taken");
  throw error;
};

const SERVER_TOTAL_TTL_MS = 30_000;

/** Bytes this user currently occupies: live items they wrote plus blobs they registered. */
async function bytesUsed(db: Queryable, uid: string): Promise<number> {
  const { rows } = await db.query<{ total: number }>(
    `SELECT (SELECT COALESCE(SUM(size), 0) FROM items WHERE author_uid = $1 AND deleted IS NULL)
          + (SELECT COALESCE(SUM(size), 0) FROM blobs WHERE owner_uid = $1) AS total`,
    [uid],
  );
  return Number(rows[0]?.total ?? 0);
}

/** Bytes stored in one space (live items plus registered blobs), or on the whole server when `spaceId` is null. */
async function bytesStored(db: Queryable, spaceId: string | null): Promise<number> {
  const { rows } = await db.query<{ total: number }>(
    `SELECT (SELECT COALESCE(SUM(size), 0) FROM items WHERE ($1::uuid IS NULL OR space_id = $1) AND deleted IS NULL)
          + (SELECT COALESCE(SUM(size), 0) FROM blobs WHERE $1::uuid IS NULL OR space_id = $1) AS total`,
    [spaceId],
  );
  return Number(rows[0]?.total ?? 0);
}

/** Groups and direct spaces share the group storage limits; personal spaces only have the per-user one. */
const isShared = (kind: string) => kind !== "personal";

/** Who a pair of uids is, in the order direct_pairs stores them. */
const orderedPair = (a: string, b: string): [string, string] => (a < b ? [a, b] : [b, a]);

/** Member access (Send) applies to groups only; contacts, personal spaces and authenticators are unchanged. */
const canSend = (m: Membership) => m.kind !== "group" || m.can_send;
/** Member access (Secrets) applies to groups only. */
const canSeeSecrets = (m: Membership) => m.kind !== "group" || m.can_see_secrets;
const sendNotAllowed = () => new ApiError(403, "send_not_allowed", "You can't send to this group");
const noSecrets = () => forbidden("You can't see this group's secrets");

/** In a group, an existing item (tombstones included) may be overwritten or deleted only by its author or the group owner. In a direct space either member may. */
function requireItemWriter(membership: { role: string; kind: string }, item: ItemRow, uid: string) {
  if (membership.kind === "group" && membership.role !== "owner" && item.author_uid !== uid) {
    throw forbidden("Only the item's author or the group owner can change it");
  }
}

/**
 * The seed in an authenticator's `otp` item never leaves its owner: the owner is the space's only
 * member. Belt and braces should anyone else ever end up in one: they can't read or write anything.
 */
function requireAuthenticatorOwner(membership: { role: string; kind: string }) {
  if (membership.kind === "authenticator" && membership.role !== "owner") throw forbidden("Only the authenticator's owner can do that");
}

/** True if `a` and `b` are contacts (a direct space with both in it) or share a group. */
async function related(db: Queryable, a: string, b: string): Promise<boolean> {
  if (a === b) return false;
  const [low, high] = orderedPair(a, b);
  const { rows } = await db.query<{ ok: boolean }>(
    `SELECT EXISTS (
       SELECT 1 FROM direct_pairs p WHERE p.uid_low = $1 AND p.uid_high = $2
         AND (SELECT count(*) FROM space_members m WHERE m.space_id = p.space_id) = 2)
     OR EXISTS (
       SELECT 1 FROM space_members x JOIN space_members y ON y.space_id = x.space_id JOIN spaces s ON s.id = x.space_id
       WHERE s.kind = 'group' AND x.uid = $1 AND y.uid = $2) AS ok`,
    [low, high],
  );
  return rows[0]?.ok === true;
}

function refuseClockSkew(...times: number[]) {
  if (times.some((t) => t > Date.now() + MAX_CLOCK_SKEW_MS)) {
    throw new ApiError(400, "clock_skew", "Your clock is ahead of the server's; check the date and time");
  }
}

async function blobPathsOfSpaces(db: Queryable, spaceIds: string[]): Promise<string[]> {
  if (spaceIds.length === 0) return [];
  const { rows } = await db.query<{ space_id: string; id: string }>("SELECT space_id, id FROM blobs WHERE space_id = ANY($1::uuid[])", [spaceIds]);
  return rows.map((r) => blobPath(r.space_id, r.id));
}

async function dropBlobs(db: Queryable, spaceId: string, blobIds: string[]): Promise<string[]> {
  if (blobIds.length === 0) return [];
  const { rows } = await db.query<{ id: string }>("DELETE FROM blobs WHERE space_id = $1 AND id = ANY($2::uuid[]) RETURNING id", [spaceId, blobIds]);
  return rows.map((r) => blobPath(spaceId, r.id));
}

// MARK: App

export function buildApp(deps: Deps): FastifyInstance {
  const { pool, storage, limits, keys } = deps;
  const changes = deps.changes ?? localChanges();
  const push = deps.push
    ? pushNotifier({ pool, sender: deps.push, windowMs: deps.pushWindowMs, log: (message, error) => app.log.warn({ error }, message) })
    : undefined;
  const feature = { emailCodes: false, geoHeaders: false, ...deps.features };
  // Request logs carry method and URL only: no IPs, and no route takes an email in its URL.
  const logger = deps.logger
    ? {
        serializers: { req: (req: { method: string; url: string }) => ({ method: req.method, url: req.url }) },
        ...(deps.logStream ? { stream: deps.logStream } : {}),
      }
    : false;
  // Base64 adds a third; leave room for the JSON envelope. Behind N trusted proxies (TRUST_PROXY, else
  // TRUSTED_PROXY_HOPS, default 1: Cloud Run's front end, or origin's gateway, which sets
  // X-Forwarded-For to the real client), the client IP is the N-th X-Forwarded-For entry from the
  // right and anything a client put before it is ignored. 0 trusts nothing. (A function, because
  // Fastify 5.12 treats `trustProxy: 1` as "trust nothing".)
  const hops = deps.trustProxyHops ?? limits.trustedProxyHops;
  const app = Fastify({ logger, bodyLimit: Math.ceil(limits.itemBytes * 1.4) + 64 * 1024, trustProxy: (_address: string, hop: number) => hop < hops });
  // Half a minute's worth after a refusal: room for a whole sync (one request per space, then uploads).
  const requests = new RateLimiter(limits.requestsPerMinute, limits.requestsPerMinute / 2);
  // Devices poll /v1/heads every few seconds; it has its own per-session bucket so polling never
  // eats into the budget of the syncs it triggers (and several devices don't add up).
  const headPolls = new RateLimiter(limits.headsPerMinute);
  const inviteLookups = new RateLimiter(limits.invitesPerMinute);

  // The server-wide cap only guards the shared database and bucket, but summing every row on the
  // server costs a full scan per upload. Each instance re-counts at most every 30 s and adds its own
  // writes in between; it may miss up to 30 s of other instances' writes, which is fine for a cap.
  // (Deletions are only seen at the next re-count, so the estimate errs on the full side.)
  let serverTotal: { bytes: number; at: number } | undefined;
  const serverBytes = async (db: Queryable) => {
    if (!serverTotal || Date.now() - serverTotal.at > SERVER_TOTAL_TTL_MS) {
      serverTotal = { bytes: await bytesStored(db, null), at: Date.now() };
    }
    return serverTotal.bytes;
  };
  const addServerBytes = (delta: number) => {
    if (serverTotal) serverTotal.bytes += delta;
  };
  const scryptSlots = new Semaphore(limits.scryptConcurrency, limits.scryptQueue);
  const serverKey = preloginKey(pool);
  serverKey.catch(() => {}); // surfaced on first prelogin instead of as an unhandled rejection
  const lastPurge = new Map<string, number>();
  const lastBlobSweep = new Map<string, number>();
  let lastAttemptSweep = 0;

  /** Deletes GCS objects after the transaction that dropped their rows committed. Failures only leak storage. */
  const deleteObjects = async (paths: string[], request: FastifyRequest) => {
    if (paths.length === 0) return;
    await storage.delete(paths).catch((error) => request.log.warn({ error, count: paths.length }, "blob delete failed"));
  };

  // Every successful write wakes the heads requests waiting for one (GET /v1/heads, `wait`).
  // The response is only sent once its transaction committed, so a woken request sees the write.
  app.addHook("onResponse", async (request, reply) => {
    if (request.method === "GET" || request.method === "HEAD" || reply.statusCode >= 400 || !request.url.startsWith("/v1/")) return;
    // Share links live outside the spaces: creating one changes nothing a device syncs.
    if (/^\/v1\/shares(?:[/?]|$)/.test(request.url)) return;
    changes.publish();
  });

  app.setErrorHandler((error, request, reply) => {
    if (error instanceof ApiError) {
      if (error.status === 429) reply.header("Retry-After", String(error.extra.retryAfter ?? 60));
      return reply.status(error.status).send({ error: error.code, message: error.message, ...error.extra });
    }
    if (error instanceof z.ZodError) {
      return reply.status(400).send({ error: "invalid", message: error.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; ") });
    }
    const status = (error as { statusCode?: number }).statusCode;
    if (status === 413) return reply.status(413).send({ error: "too_large", message: "Request body too large" });
    if (status && status >= 400 && status < 500) return reply.status(status).send({ error: "invalid", message: (error as Error).message });
    request.log.error(error);
    return reply.status(500).send({ error: "internal", message: "Something went wrong" });
  });

  // Not /healthz: Cloud Run's front end reserves that path and answers it with its own 404.
  app.get("/health", async () => ({ ok: true }));

  const PUBLIC_ROUTES = new Set(["/v1/auth/prelogin", "/v1/auth/signup", "/v1/auth/login", "/v1/auth/passwordless/signup", "/v1/auth/origin"]);
  /** The new device's side of device requests and recoveries authenticates with the request secret instead. */
  const PUBLIC_PREFIXES = ["/v1/auth/device-requests", "/v1/auth/recovery"];
  const isPublic = (path: string) => PUBLIC_ROUTES.has(path) || PUBLIC_PREFIXES.some((p) => path === p || path.startsWith(p + "/"));

  app.addHook("onRequest", async (request) => {
    const path = request.url.split("?")[0]!;
    if (!request.url.startsWith("/v1/") || isPublic(path) || isPublicShareOpen(request.method, path)) return;
    const header = request.headers.authorization ?? "";
    const token = header.startsWith("Bearer ") ? header.slice(7).trim() : "";
    if (!token) throw new ApiError(401, "unauthenticated", "Sign in first");
    const hash = tokenHash(token);
    const { rows } = await pool.query<{ uid: string; id: string; kind: string; stale: boolean; identity_sub: string | null }>(
      `SELECT s.uid, s.id, s.kind, s.last_used_at < now() - interval '1 hour' AS stale, u.identity_sub
       FROM sessions s JOIN users u ON u.uid = s.uid WHERE s.token_hash = $1 AND s.expires_at > now()`,
      [hash],
    );
    const session = rows[0];
    if (!session) throw new ApiError(401, "unauthenticated", "Your session ended; sign in again");
    const wait = request.url.split("?")[0] === "/v1/heads" ? headPolls.take(hash.toString("hex")) : requests.take(session.id);
    if (wait > 0) throw new ApiError(429, "rate_limited", "Too many requests", { retryAfter: wait });
    if (session.identity_sub && (await deps.origin?.blocked(session.identity_sub))) {
      throw new ApiError(403, "blocked", "Your Origin account can't use Clipboard2; ask the owner for access");
    }
    if (session.stale) {
      // Password sessions slide; device sessions keep the hard expiry of their window.
      await pool.query(
        `UPDATE sessions SET last_used_at = now(),
           expires_at = CASE WHEN kind = 'password' THEN now() + make_interval(days => $2) ELSE expires_at END
         WHERE token_hash = $1`,
        [hash, SESSION_DAYS],
      );
    }
    request.caller = { uid: session.uid, tokenHash: hash, sessionId: session.id, sessionKind: session.kind };
  });

  /**
   * Shared per-IP and per-email throttle for prelogin, signup and login (and password checks), counted
   * in Postgres in fixed one-minute windows so it holds across instances.
   */
  const throttleAuth = async (request: FastifyRequest, subject: string) => {
    const key = await serverKey;
    const byIp = rateKey(key, `ip:${request.ip}`);
    const { rows } = await pool.query<{ key: Buffer; hits: number; wait: number }>(
      `INSERT INTO auth_attempts (key, window_start, hits) VALUES ($1, date_trunc('minute', now()), 1), ($2, date_trunc('minute', now()), 1)
       ON CONFLICT (key, window_start) DO UPDATE SET hits = auth_attempts.hits + 1
       RETURNING key, hits, ceil(extract(epoch FROM window_start + interval '1 minute' - now()))::int AS wait`,
      [byIp, rateKey(key, `email:${subject}`)],
    );
    const over = rows.filter((r) => r.hits > (r.key.equals(byIp) ? limits.authPerMinutePerIp : limits.authPerMinutePerEmail));
    if (Date.now() - lastAttemptSweep > 60_000) {
      lastAttemptSweep = Date.now();
      pool.query("DELETE FROM auth_attempts WHERE window_start < now() - interval '2 minutes'").catch(() => {});
    }
    if (over.length) {
      const wait = Math.max(1, ...over.map((r) => r.wait));
      throw new ApiError(429, "rate_limited", "Too many attempts; wait a moment", { retryAfter: wait });
    }
  };

  /** Runs scrypt work in one of the few slots; beyond the queue the caller is told to come back. */
  const withScrypt = <T>(fn: () => Promise<T>): Promise<T> => {
    const running = scryptSlots.run(fn);
    if (!running) throw new ApiError(429, "rate_limited", "The server is busy; try again in a moment", { retryAfter: 2 });
    return running;
  };

  const geoOf = (request: FastifyRequest): Geo | null => {
    if (deps.geo) return deps.geo(request);
    if (!feature.geoHeaders) return null;
    const header = (name: string) => {
      const value = request.headers[name];
      const text = (Array.isArray(value) ? value[0] : value)?.trim();
      return text ? text.slice(0, 80) : null;
    };
    const country = header("x-client-geo-country");
    return country ? { country: country.toUpperCase(), city: header("x-client-geo-city") } : null;
  };

  /** A password session slides 30 days from its last use; a device session ends at its window, hard. */
  const startSession = async (db: Queryable, uid: string, device: string | undefined | null, options: SessionOptions = {}) => {
    const token = newSessionToken();
    const kind = options.kind ?? "password";
    const windowMs = kind === "device" ? (options.windowMs ?? null) : null;
    const { rows } = await db.query<{ expires_at: Date; id: string }>(
      `INSERT INTO sessions (token_hash, uid, device_name, expires_at, kind, platform, device_public_key, window_ms, country, city)
       VALUES ($1, $2, $3,
         CASE WHEN $5::text = 'password' THEN now() + make_interval(days => $4)
              WHEN $8::bigint IS NULL THEN now() + make_interval(years => $11)
              ELSE now() + make_interval(secs => $8::bigint / 1000.0) END,
         $5, $6, $7, $8, $9, $10)
       RETURNING expires_at, id`,
      [
        tokenHash(token),
        uid,
        device ?? null,
        SESSION_DAYS,
        kind,
        options.platform ?? null,
        options.devicePublicKey ?? null,
        windowMs,
        options.geo?.country ?? null,
        options.geo?.city ?? null,
        INDEFINITE_YEARS,
      ],
    );
    const indefinite = kind === "device" && windowMs === null;
    return { token, expiresAt: indefinite ? null : rows[0]!.expires_at.getTime(), sessionId: rows[0]!.id };
  };

  const indexOf = (address: string) => emailIndex(keys, address);

  /**
   * Checks authKey against the stored scrypt hash; null for unknown users (or accounts without a
   * password) after the same work. By email it finds the account holding the address, or one whose
   * unverified address a verified account took over (so its password still works).
   */
  const checkAuthKey = async (db: Queryable, where: { uid?: string; email?: string }, key: Buffer) => {
    const { rows } = await db.query<{ uid: string; auth_salt: Buffer; auth_hash: Buffer }>(
      where.uid ? "SELECT uid, auth_salt, auth_hash FROM users WHERE uid = $1 AND auth_hash IS NOT NULL" : PASSWORD_USER_BY_EMAIL,
      [where.uid ?? indexOf(where.email!)],
    );
    const user = rows[0];
    if (!user) {
      await withScrypt(() => burnScrypt(key));
      return null;
    }
    return (await withScrypt(() => verifyAuthKey(key, user.auth_salt, user.auth_hash))) ? user.uid : null;
  };

  // MARK: Account

  /**
   * `kdf` and `wrappedAccountKey` are null for passwordless accounts (only Macs that know them ever
   * see one). `emailReleased`: a verified account took this unverified address; change it.
   */
  const accountJson = (r: UserRow) => ({
    uid: r.uid,
    email: r.email_enc ? decryptEmail(keys, r.email_enc) : (r.email ?? ""),
    emailVerified: r.email_verified,
    emailReleased: r.email_index === null && r.email === null,
    username: r.username,
    kdf: r.kdf_salt ? { alg: "pbkdf2-sha256", salt: r.kdf_salt.toString("base64"), iterations: r.kdf_iterations } : null,
    wrappedAccountKey: r.wrapped_account_key ? r.wrapped_account_key.toString("base64") : null,
    hasPassword: r.wrapped_account_key !== null,
    publicKey: r.public_key.toString("base64"),
    wrappedPrivateKey: r.wrapped_private_key.toString("base64"),
    personalSpaceId: r.personal_space_id,
    /** Signed in with Origin, or linked to it (docs/features/origin-identity.md). */
    originLinked: r.identity_sub !== null,
  });

  app.post("/v1/auth/prelogin", async (request) => {
    const body = preloginBody.parse(request.body);
    await throttleAuth(request, body.email);
    const { rows } = await pool.query<{ kdf_salt: Buffer; kdf_iterations: number }>(PASSWORD_USER_BY_EMAIL, [indexOf(body.email)]);
    const user = rows[0];
    const salt = user ? user.kdf_salt : fakeSalt(await serverKey, body.email);
    return { kdf: { alg: "pbkdf2-sha256", salt: salt.toString("base64"), iterations: user?.kdf_iterations ?? FAKE_KDF_ITERATIONS } };
  });

  /**
   * What lets this sign-up in: an open sign-up code (returned so the transaction can consume it) or an
   * open group invite (consumed later, by joining). Throws invite_required / invite_invalid.
   */
  const signupInvite = async (db: Queryable, body: { signupCode?: string; groupInviteId?: string }): Promise<{ signupCodeId: string | null }> => {
    if (body.signupCode !== undefined) {
      const normalized = normalizeSignupCode(body.signupCode);
      if (!normalized) throw inviteInvalid();
      const { rows } = await db.query<{ id: string }>("SELECT id FROM signup_codes WHERE code_hash = $1 AND used_at IS NULL AND expires_at > now()", [
        signupCodeHash(normalized),
      ]);
      if (!rows[0]) throw inviteInvalid();
      return { signupCodeId: rows[0].id };
    }
    if (body.groupInviteId !== undefined) {
      const found = await db.query("SELECT 1 FROM invites i JOIN spaces s ON s.id = i.space_id WHERE i.id = $1 AND i.expires_at > now() AND s.kind = 'group'", [
        body.groupInviteId,
      ]);
      if (!found.rowCount) throw inviteInvalid();
      return { signupCodeId: null };
    }
    throw new ApiError(403, "invite_required", "Signing up needs an invite code");
  };

  app.post("/v1/auth/signup", async (request, reply) => {
    const body = signupBody.parse(request.body);
    await throttleAuth(request, body.email);
    // Checked before the scrypt work (and before the email check, so it can't probe for accounts), then again in the transaction.
    await signupInvite(pool, body);
    const verifier = await withScrypt(() => hashAuthKey(body.authKey));
    const index = indexOf(body.email);
    const result = await tx(pool, async (db) => {
      const existing = await db.query("SELECT 1 FROM users WHERE email_index = $1", [index]);
      if (existing.rowCount) throw new ApiError(409, "conflict", "An account with that email already exists");
      if (body.username) {
        const taken = await db.query("SELECT 1 FROM users WHERE lower(username) = lower($1)", [body.username]);
        if (taken.rowCount) throw usernameTaken();
      }
      const invite = await signupInvite(db, body);
      const { rows } = await db.query(
        `INSERT INTO users (uid, email_index, email_enc, fallback_name, username, auth_salt, auth_hash, kdf_salt, kdf_iterations, wrapped_account_key, public_key, wrapped_private_key, personal_space_id)
         VALUES ($1, $12, $2, $13, $3, $4, $5, $6, $7, $8, $9, $10, $11) RETURNING *`,
        [
          body.uid,
          encryptEmail(keys, body.email),
          body.username ?? null,
          verifier.salt,
          verifier.hash,
          body.kdf.salt,
          body.kdf.iterations,
          body.wrappedAccountKey,
          body.publicKey,
          body.wrappedPrivateKey,
          body.personalSpace.id,
          index,
          body.username ? null : body.email.split("@")[0],
        ],
      );
      await db.query("INSERT INTO spaces (id, kind, owner_uid) VALUES ($1, 'personal', $2)", [body.personalSpace.id, body.uid]);
      await db.query("INSERT INTO space_members (space_id, uid, role, wrapped_key) VALUES ($1, $2, 'owner', $3)", [
        body.personalSpace.id,
        body.uid,
        body.personalSpace.wrappedKey,
      ]);
      if (invite.signupCodeId) {
        // A concurrent sign-up with the same code waits on the row and then finds it used.
        const used = await db.query("UPDATE signup_codes SET used_at = now(), used_by = $2 WHERE id = $1 AND used_at IS NULL AND expires_at > now()", [
          invite.signupCodeId,
          body.uid,
        ]);
        if (!used.rowCount) throw inviteInvalid();
      }
      const { token, expiresAt } = await startSession(db, body.uid, body.deviceName, { geo: geoOf(request) });
      return { token, expiresAt, account: accountJson(rows[0]) };
    }).catch((error: { code?: string; constraint?: string }) => {
      if (isUsernameConflict(error)) throw usernameTaken();
      if (error.code === "23505") throw new ApiError(409, "conflict", "An account with that email already exists");
      throw error;
    });
    return reply.status(201).send(result);
  });

  app.post("/v1/auth/login", async (request) => {
    const body = loginBody.parse(request.body);
    await throttleAuth(request, body.email);
    const uid = await checkAuthKey(pool, { email: body.email }, body.authKey);
    if (!uid) throw new ApiError(401, "invalid_credentials", "Wrong email or password");
    const { rows } = await pool.query("SELECT * FROM users WHERE uid = $1", [uid]);
    const { token, expiresAt } = await startSession(pool, uid, body.deviceName, { platform: body.platform ?? null, geo: geoOf(request) });
    return { token, expiresAt, account: accountJson(rows[0]) };
  });

  app.post("/v1/auth/logout", async (request, reply) => {
    await pool.query("DELETE FROM sessions WHERE token_hash = $1", [request.caller.tokenHash]);
    return reply.status(204).send();
  });

  app.get("/v1/account", async (request) => {
    const { rows } = await pool.query("SELECT * FROM users WHERE uid = $1", [request.caller.uid]);
    if (!rows[0]) throw new ApiError(404, "no_account", "No sync account");
    return accountJson(rows[0]);
  });

  app.put("/v1/account/username", async (request) => {
    const body = usernameBody.parse(request.body);
    const { rows } = await pool
      .query<{ username: string }>("UPDATE users SET username = $2, fallback_name = NULL WHERE uid = $1 RETURNING username", [
        request.caller.uid,
        body.username,
      ])
      .catch((error: { code?: string; constraint?: string }) => {
        if (isUsernameConflict(error)) throw usernameTaken();
        throw error;
      });
    if (!rows[0]) throw new ApiError(404, "no_account", "No sync account");
    return { username: rows[0].username };
  });

  app.put("/v1/account/password", async (request, reply) => {
    const body = passwordBody.parse(request.body);
    const { uid, tokenHash: current } = request.caller;
    await throttleAuth(request, `uid:${uid}`);
    if (!(await checkAuthKey(pool, { uid }, body.authKey))) throw new ApiError(401, "invalid_credentials", "Your current password is wrong");
    const verifier = await withScrypt(() => hashAuthKey(body.newAuthKey));
    await tx(pool, async (db) => {
      await db.query(
        "UPDATE users SET auth_salt = $2, auth_hash = $3, kdf_salt = $4, kdf_iterations = $5, wrapped_account_key = $6 WHERE uid = $1",
        [uid, verifier.salt, verifier.hash, body.kdf.salt, body.kdf.iterations, body.wrappedAccountKey],
      );
      await db.query("DELETE FROM sessions WHERE uid = $1 AND token_hash <> $2", [uid, current]);
    });
    return reply.status(204).send();
  });

  app.delete("/v1/account", async (request, reply) => {
    const body = deleteAccountBody.parse(request.body);
    const { uid } = request.caller;
    await throttleAuth(request, `uid:${uid}`);
    if (body.authKey) {
      if (!(await checkAuthKey(pool, { uid }, body.authKey))) throw new ApiError(401, "invalid_credentials", "Wrong password");
    } else {
      // Passwordless or linked to Origin: a device session confirms with the username, typed. Other accounts need the password.
      const { rows } = await pool.query<{ username: string | null; has_password: boolean }>(
        "SELECT username, auth_hash IS NOT NULL AND identity_sub IS NULL AS has_password FROM users WHERE uid = $1",
        [uid],
      );
      const user = rows[0];
      if (!user || user.has_password || request.caller.sessionKind !== "device") throw new ApiError(401, "invalid_credentials", "Wrong password");
      if (!body.confirm || !user.username || body.confirm.trim().normalize("NFC").toLowerCase() !== user.username.toLowerCase()) {
        throw new ApiError(400, "invalid", "Type your username to confirm");
      }
    }
    const paths = await tx(pool, async (db) => {
      // Every direct space they're in or were asked into goes for both people, items and blobs included.
      const { rows: direct } = await db.query<{ id: string }>(
        `SELECT s.id FROM spaces s WHERE s.kind = 'direct' AND (
           EXISTS (SELECT 1 FROM space_members m WHERE m.space_id = s.id AND m.uid = $1)
           OR EXISTS (SELECT 1 FROM contact_requests r WHERE r.space_id = s.id AND r.recipient = $1))
         ORDER BY s.id FOR UPDATE`,
        [uid],
      );
      const directIds = direct.map((r) => r.id);
      const directPaths = await blobPathsOfSpaces(db, directIds);
      await db.query("DELETE FROM spaces WHERE id = ANY($1::uuid[])", [directIds]);
      const owned = await db.query<{ id: string }>("SELECT id FROM spaces WHERE owner_uid = $1", [uid]);
      const paths = await blobPathsOfSpaces(
        db,
        owned.rows.map((r) => r.id),
      );
      paths.push(...directPaths);
      // Items they wrote in other people's groups become `user` tombstones with their blobs dropped,
      // so nothing is left counting against nobody. Space by space, locked like any item write.
      const { rows: elsewhere } = await db.query<{ space_id: string }>(
        `SELECT DISTINCT i.space_id FROM items i JOIN spaces s ON s.id = i.space_id
         WHERE i.author_uid = $1 AND i.deleted IS NULL AND s.owner_uid <> $1 ORDER BY i.space_id`,
        [uid],
      );
      for (const { space_id: spaceId } of elsewhere) {
        await db.query("SELECT 1 FROM spaces WHERE id = $1 FOR NO KEY UPDATE", [spaceId]);
        const { rows: gone } = await db.query<{ blob_ids: string[] }>(
          `WITH gone AS (
             SELECT id, blob_ids FROM items WHERE space_id = $1 AND author_uid = $2 AND deleted IS NULL FOR UPDATE)
           UPDATE items i SET seq = nextval('item_seq'), deleted = 'user', deleted_at = now(), updated_at = GREATEST(i.updated_at, $3),
             ciphertext = NULL, blob_ids = '{}', size = 0
           FROM gone g WHERE i.space_id = $1 AND i.id = g.id
           RETURNING g.blob_ids`,
          [spaceId, uid, Date.now()],
        );
        paths.push(
          ...(await dropBlobs(
            db,
            spaceId,
            gone.flatMap((g) => g.blob_ids),
          )),
        );
      }
      // Their uploads elsewhere that no live item uses any more.
      const { rows: unused } = await db.query<{ space_id: string; id: string }>(
        `DELETE FROM blobs b WHERE b.owner_uid = $1
           AND NOT EXISTS (SELECT 1 FROM spaces s WHERE s.id = b.space_id AND s.owner_uid = $1)
           AND NOT EXISTS (SELECT 1 FROM items i WHERE i.space_id = b.space_id AND b.id = ANY(i.blob_ids) AND i.deleted IS NULL)
         RETURNING b.space_id, b.id`,
        [uid],
      );
      paths.push(...unused.map((r) => blobPath(r.space_id, r.id)));
      // Cascades to sessions, owned spaces (items, blobs, members, invites; authenticators included), their sign-up codes, share links and memberships elsewhere.
      await db.query("DELETE FROM users WHERE uid = $1", [uid]);
      return paths;
    });
    await deleteObjects(paths, request);
    return reply.status(204).send();
  });

  // MARK: Sessions

  /**
   * Push (PROTOCOL.md → Push): an iOS session registers its APNs device token, and the sources it
   * doesn't want alerts from. A token moves to the session that registers it last, so a reinstalled
   * app never gets alerts twice.
   */
  const pushTokenBody = z.object({
    token: z.string().regex(/^[0-9a-f]{32,200}$/i),
    environment: z.enum(["production", "sandbox"]).default("production"),
    off: z.array(z.enum(PUSH_SOURCES)).max(PUSH_SOURCES.length).default([]),
  });
  app.put("/v1/push-token", async (request) => {
    const body = pushTokenBody.parse(request.body);
    const token = body.token.toLowerCase();
    await tx(pool, async (db) => {
      await db.query("UPDATE sessions SET push_token = NULL, push_env = NULL, push_off = '{}' WHERE push_token = $1 AND token_hash <> $2", [token, request.caller.tokenHash]);
      await db.query("UPDATE sessions SET push_token = $1, push_env = $2, push_off = $3 WHERE token_hash = $4",
        [token, body.environment, [...new Set(body.off)], request.caller.tokenHash]);
    });
    return { enabled: push !== undefined };
  });

  app.delete("/v1/push-token", async (request, reply) => {
    await pool.query("UPDATE sessions SET push_token = NULL, push_env = NULL WHERE token_hash = $1", [request.caller.tokenHash]);
    return reply.status(204).send();
  });

  app.get("/v1/sessions", async (request) => {
    const { rows } = await pool.query(
      `SELECT ${SESSION_COLUMNS}, token_hash = $2 AS current FROM sessions
       WHERE uid = $1 AND expires_at > now() ORDER BY last_used_at DESC, created_at DESC`,
      [request.caller.uid, request.caller.tokenHash],
    );
    return { sessions: rows.map(sessionJson) };
  });

  app.delete<{ Params: { id: string } }>("/v1/sessions/:id", async (request, reply) => {
    const id = uuid.parse(request.params.id);
    const result = await pool.query("DELETE FROM sessions WHERE id = $1 AND uid = $2", [id, request.caller.uid]);
    if (!result.rowCount) throw notFound();
    return reply.status(204).send();
  });

  // MARK: Sign-up codes

  app.post("/v1/signup-codes", async (request, reply) => {
    const { uid } = request.caller;
    const created = await tx(pool, async (db) => {
      await db.query("SELECT 1 FROM users WHERE uid = $1 FOR UPDATE", [uid]);
      const open = await db.query<{ n: number }>(
        "SELECT count(*)::int AS n FROM signup_codes WHERE created_by = $1 AND used_at IS NULL AND expires_at > now()",
        [uid],
      );
      if ((open.rows[0]?.n ?? 0) >= limits.signupCodesPerUser) {
        throw new ApiError(429, "too_many_codes", `You can have at most ${limits.signupCodesPerUser} open invite codes`);
      }
      return issueSignupCode(db, uid);
    });
    return reply.status(201).send(created);
  });

  app.get("/v1/signup-codes", async (request) => {
    const { rows } = await pool.query<{ id: string; created_at: Date; expires_at: Date }>(
      "SELECT id, created_at, expires_at FROM signup_codes WHERE created_by = $1 AND used_at IS NULL AND expires_at > now() ORDER BY created_at",
      [request.caller.uid],
    );
    return { codes: rows.map((r) => ({ id: r.id, createdAt: r.created_at.getTime(), expiresAt: r.expires_at.getTime() })) };
  });

  app.delete<{ Params: { id: string } }>("/v1/signup-codes/:id", async (request, reply) => {
    const id = uuid.parse(request.params.id);
    const result = await pool.query("DELETE FROM signup_codes WHERE id = $1 AND created_by = $2 AND used_at IS NULL", [id, request.caller.uid]);
    if (!result.rowCount) throw notFound();
    return reply.status(204).send();
  });

  // MARK: Contact helpers

  /** Contacts count pending requests (either way), accepted contacts and open codes. */
  const requireContactRoom = async (db: Queryable, uid: string, message = `You can have at most ${limits.contactsPerUser} contacts`) => {
    const { rows } = await db.query<{ n: number }>(
      `SELECT (SELECT count(*) FROM direct_pairs WHERE uid_low = $1 OR uid_high = $1)
            + (SELECT count(*) FROM invites i JOIN spaces s ON s.id = i.space_id
               WHERE i.created_by = $1 AND s.kind = 'direct' AND i.expires_at > now()) AS n`,
      [uid],
    );
    if (Number(rows[0]?.n ?? 0) >= limits.contactsPerUser) throw new ApiError(403, "quota_exceeded", message);
  };

  /**
   * Housekeeping: deletes direct spaces that still have one member, no pending request and no code
   * that expired less than a day ago (declined, cancelled, expired, or the other person's account
   * went). At most every 10 minutes per instance, piggybacking on GET /v1/spaces, which every client
   * calls each sync tick. Spaces younger than a day are left alone so nothing mid-creation is touched.
   */
  let lastDirectSweep = 0;
  const sweepDirectSpaces = async (request: FastifyRequest) => {
    if (Date.now() - lastDirectSweep < 600_000) return;
    lastDirectSweep = Date.now();
    const paths = await tx(pool, async (db) => {
      const { rows } = await db.query<{ id: string }>(
        `SELECT s.id FROM spaces s
         WHERE s.kind = 'direct' AND s.created_at < now() - interval '1 day'
           AND (SELECT count(*) FROM space_members m WHERE m.space_id = s.id) < 2
           AND NOT EXISTS (SELECT 1 FROM contact_requests r WHERE r.space_id = s.id)
           AND NOT EXISTS (SELECT 1 FROM invites i WHERE i.space_id = s.id AND i.expires_at > now() - interval '1 day')
         ORDER BY s.id LIMIT 500 FOR UPDATE SKIP LOCKED`,
      );
      const ids = rows.map((r) => r.id);
      const paths = await blobPathsOfSpaces(db, ids);
      await db.query("DELETE FROM spaces WHERE id = ANY($1::uuid[])", [ids]);
      return paths;
    }).catch((error) => {
      request.log.warn({ error }, "direct space sweep failed");
      return [] as string[];
    });
    await deleteObjects(paths, request);
  };

  // MARK: Spaces and groups

  // No emails: members see each other's username, or the email's local part as in Space.members.
  type MemberRow = { uid: string; username: string | null; name: string; role: string; can_send: boolean; can_see_secrets: boolean };
  const MEMBER_SELECT = `SELECT m.uid, u.username, COALESCE(u.username, u.fallback_name, '') AS name, m.role, m.can_send, m.can_see_secrets
    FROM space_members m JOIN users u ON u.uid = m.uid WHERE m.space_id = $1`;
  const memberJson = (r: MemberRow) => ({
    uid: r.uid,
    username: r.username,
    name: r.name,
    role: r.role,
    canSend: r.can_send,
    canSeeSecrets: r.can_see_secrets,
  });

  const spaceJson = (r: {
    id: string;
    kind: string;
    role: string;
    owner_uid: string;
    wrapped_key: Buffer;
    encrypted_name: Buffer | null;
    member_count: number;
    members: { uid: string; name: string }[];
    can_send: boolean;
    can_see_secrets: boolean;
    created_at: Date;
  }) => ({
    id: r.id,
    kind: r.kind,
    role: r.role,
    ownerUid: r.owner_uid,
    wrappedKey: r.wrapped_key.toString("base64"),
    encryptedName: r.encrypted_name ? r.encrypted_name.toString("base64") : null,
    memberCount: Number(r.member_count),
    members: r.members,
    // The caller's own access; only groups have it.
    ...(r.kind === "group" ? { canSend: r.can_send, canSeeSecrets: r.can_see_secrets } : {}),
    createdAt: r.created_at.getTime(),
  });

  // members: display name is the username, else the email's local part. Owner first, then by join order.
  const SPACE_SELECT = `SELECT s.id, s.kind, m.role, s.owner_uid, m.wrapped_key, s.encrypted_name, s.created_at, m.can_send, m.can_see_secrets,
      (SELECT count(*) FROM space_members x WHERE x.space_id = s.id) AS member_count,
      (SELECT COALESCE(json_agg(json_build_object('uid', x.uid, 'name', COALESCE(u.username, u.fallback_name, ''))
                                ORDER BY x.role DESC, x.added_at, x.uid), '[]'::json)
         FROM space_members x JOIN users u ON u.uid = x.uid WHERE x.space_id = s.id) AS members
    FROM space_members m JOIN spaces s ON s.id = m.space_id`;

  app.get("/v1/spaces", async (request) => {
    const query = spacesQuery.parse(request.query);
    const include = (query.include ?? "").split(",");
    await sweepDirectSpaces(request);
    // Direct spaces only once both people are in: pending ones are in /v1/contacts/requests and /invites.
    const { rows } = await pool.query(
      `${SPACE_SELECT} WHERE m.uid = $1
         AND (s.kind <> 'direct' OR ($2 AND (SELECT count(*) FROM space_members x WHERE x.space_id = s.id) = 2))
         AND (s.kind <> 'authenticator' OR $3)
       ORDER BY s.kind DESC, s.created_at`,
      [request.caller.uid, include.includes("direct"), include.includes("authenticator")],
    );
    return { spaces: rows.map(spaceJson) };
  });

  /**
   * What changed, cheaply: polled every few seconds so a device runs its full sync only when
   * something did (PROTOCOL.md → Heads). One statement: per membership one backward probe of
   * items_changes; the revisions hash the few rows that feed /v1/spaces, /v1/shared-codes, the
   * owner's share lists and the contact lists. Secrets a member can't see never move their head.
   */
  const headsOf = async (uid: string) => {
    const { rows } = await pool.query<{ heads: Record<string, number | null>; spaces: string; codes: string; contacts: string; security: string }>(
      `WITH mine AS (
         SELECT m.space_id, m.role, m.can_send, m.can_see_secrets, m.wrapped_key, s.kind, s.owner_uid, s.encrypted_name
         FROM space_members m JOIN spaces s ON s.id = m.space_id WHERE m.uid = $1)
       SELECT
         (SELECT COALESCE(json_object_agg(mine.space_id, (
             SELECT i.seq FROM items i
             WHERE i.space_id = mine.space_id AND NOT (mine.kind = 'group' AND NOT mine.can_see_secrets AND i.category = 'secret')
             ORDER BY i.seq DESC LIMIT 1)), '{}'::json) FROM mine) AS heads,
         (SELECT md5(COALESCE(string_agg(concat_ws('|', mine.space_id, mine.kind, mine.role, mine.owner_uid, mine.can_send, mine.can_see_secrets,
                   md5(mine.wrapped_key), md5(COALESCE(mine.encrypted_name, ''::bytea)),
                   (SELECT string_agg(concat_ws(':', x.uid, x.role, ${nameOf}), ',' ORDER BY x.uid)
                      FROM space_members x JOIN users u ON u.uid = x.uid WHERE x.space_id = mine.space_id)),
                 ';' ORDER BY mine.space_id), '')) FROM mine) AS spaces,
         (SELECT md5(COALESCE(string_agg(concat_ws('|', a.space_id, a.recipient_uid, a.codes_until, a.updated_at, a.owner_name),
                   ';' ORDER BY a.space_id, a.recipient_uid), ''))
            FROM (SELECT a.space_id, a.recipient_uid, a.codes_until, a.updated_at, ${nameOf} AS owner_name
                    FROM authenticator_shares a JOIN spaces s ON s.id = a.space_id JOIN users u ON u.uid = s.owner_uid
                    WHERE a.recipient_uid = $1
                  UNION ALL
                  SELECT a.space_id, a.recipient_uid, a.codes_until, a.updated_at, NULL
                    FROM authenticator_shares a JOIN mine ON mine.space_id = a.space_id
                    WHERE mine.kind = 'authenticator' AND mine.role = 'owner') a) AS codes,
         md5(concat(
           (SELECT string_agg(concat_ws('|', r.space_id, r.requester, r.recipient), ';' ORDER BY r.space_id)
              FROM contact_requests r WHERE r.requester = $1 OR r.recipient = $1),
           '#',
           (SELECT string_agg(i.id, ';' ORDER BY i.id) FROM invites i JOIN spaces s ON s.id = i.space_id
              WHERE i.created_by = $1 AND s.kind = 'direct' AND i.expires_at > now()))) AS contacts,
         ${SECURITY_REVISION} AS security`,
      [uid],
    );
    const row = rows[0]!;
    // An empty space has head 0, like a cursor that has seen nothing.
    const heads = Object.fromEntries(Object.entries(row.heads).map(([id, seq]) => [id, Number(seq ?? 0)]));
    const value = { heads, spaces: row.spaces, codes: row.codes, contacts: row.contacts, security: row.security };
    return { ...value, rev: headsRevision(value) };
  };

  /**
   * With `wait` and the `rev` the client last saw, the answer is held until something moves or
   * `wait` seconds pass (capped), so a device hears of a change as soon as it's written instead
   * of at its next poll. Any write wakes every waiter, which recomputes and waits again when its
   * own heads didn't move. Clients without `wait` get the answer at once, as before.
   */
  const headsQuery = z.object({ wait: z.coerce.number().int().min(0).max(3600).optional(), rev: z.string().max(64).optional() });
  // Shutting down: waiting heads requests answer at once instead of holding app.close() up.
  const closing = new AbortController();
  app.addHook("preClose", async () => closing.abort());
  app.addHook("onClose", async () => push?.close());
  app.get("/v1/heads", async (request, reply) => {
    const { wait, rev } = headsQuery.parse(request.query);
    const { uid } = request.caller;
    let current = await headsOf(uid);
    if (!wait || !rev || current.rev !== rev) return current;
    const deadline = Date.now() + Math.min(wait, limits.headsWaitSeconds) * 1000;
    // The client hung up (or the server is closing): stop waiting.
    const gone = new AbortController();
    const onClose = () => gone.abort();
    reply.raw.once("close", onClose);
    closing.signal.addEventListener("abort", onClose, { once: true });
    try {
      for (let left = deadline - Date.now(); left > 0 && !gone.signal.aborted; left = deadline - Date.now()) {
        await changes.next(left, gone.signal);
        if (gone.signal.aborted) break;
        // After a write or the timeout (which covers time-based changes, such as an expired code).
        current = await headsOf(uid);
        if (current.rev !== rev) break;
      }
    } finally {
      reply.raw.off("close", onClose);
      closing.signal.removeEventListener("abort", onClose);
    }
    return current;
  });

  app.post("/v1/groups", async (request, reply) => {
    const body = groupBody.parse(request.body);
    const { uid } = request.caller;
    const row = await tx(pool, async (db) => {
      const user = await db.query("SELECT 1 FROM users WHERE uid = $1 FOR UPDATE", [uid]);
      if (!user.rowCount) throw new ApiError(404, "no_account", "No sync account yet");
      const owned = await db.query<{ n: number }>("SELECT count(*)::int AS n FROM spaces WHERE owner_uid = $1 AND kind = 'group'", [uid]);
      if ((owned.rows[0]?.n ?? 0) >= limits.groupsOwned) throw new ApiError(403, "quota_exceeded", `You can own at most ${limits.groupsOwned} groups`);
      await db.query("INSERT INTO spaces (id, kind, owner_uid, encrypted_name) VALUES ($1, 'group', $2, $3)", [body.id, uid, body.encryptedName]);
      await db.query("INSERT INTO space_members (space_id, uid, role, wrapped_key) VALUES ($1, $2, 'owner', $3)", [body.id, uid, body.wrappedKey]);
      const { rows } = await db.query(`${SPACE_SELECT} WHERE m.uid = $1 AND s.id = $2`, [uid, body.id]);
      return rows[0];
    }).catch((error: { code?: string }) => {
      if (error.code === "23505") throw new ApiError(409, "conflict", "That id is already taken");
      throw error;
    });
    return reply.status(201).send(spaceJson(row));
  });

  app.patch<{ Params: { id: string } }>("/v1/groups/:id", async (request, reply) => {
    const id = uuid.parse(request.params.id);
    const body = renameBody.parse(request.body);
    await requireGroupOwner(pool, id, request.caller.uid);
    await pool.query("UPDATE spaces SET encrypted_name = $2 WHERE id = $1", [id, body.encryptedName]);
    return reply.status(204).send();
  });

  app.delete<{ Params: { id: string } }>("/v1/groups/:id", async (request, reply) => {
    const id = uuid.parse(request.params.id);
    const paths = await tx(pool, async (db) => {
      await requireGroupOwner(db, id, request.caller.uid);
      const paths = await blobPathsOfSpaces(db, [id]);
      await db.query("DELETE FROM spaces WHERE id = $1", [id]);
      return paths;
    });
    await deleteObjects(paths, request);
    return reply.status(204).send();
  });

  app.get<{ Params: { id: string } }>("/v1/groups/:id/members", async (request) => {
    const id = uuid.parse(request.params.id);
    const membership = await requireMember(pool, id, request.caller.uid);
    if (membership.kind !== "group") throw notFound();
    const { rows } = await pool.query<MemberRow>(`${MEMBER_SELECT} ORDER BY m.role DESC, m.added_at, m.uid`, [id]);
    return { members: rows.map(memberJson) };
  });

  app.patch<{ Params: { id: string; uid: string } }>("/v1/groups/:id/members/:uid", async (request) => {
    const id = uuid.parse(request.params.id);
    const target = request.params.uid;
    const body = memberAccessBody.parse(request.body);
    return tx(pool, async (db) => {
      await requireGroupOwner(db, id, request.caller.uid);
      const found = await db.query<{ role: string }>("SELECT role FROM space_members WHERE space_id = $1 AND uid = $2 FOR UPDATE", [id, target]);
      if (!found.rows[0]) throw notFound();
      if (found.rows[0].role === "owner") throw new ApiError(400, "invalid", "The owner always has full access");
      await db.query(
        `UPDATE space_members SET can_send = COALESCE($3, can_send), can_see_secrets = COALESCE($4, can_see_secrets)
         WHERE space_id = $1 AND uid = $2`,
        [id, target, body.canSend ?? null, body.canSeeSecrets ?? null],
      );
      const { rows } = await db.query<MemberRow>(`${MEMBER_SELECT} AND m.uid = $2`, [id, target]);
      return memberJson(rows[0]!);
    });
  });

  // MARK: Invites

  app.post<{ Params: { id: string } }>("/v1/groups/:id/invites", async (request, reply) => {
    const id = uuid.parse(request.params.id);
    const body = inviteBody.parse(request.body);
    const expiresAt = await tx(pool, async (db) => {
      await requireGroupOwner(db, id, request.caller.uid);
      await db.query("SELECT 1 FROM spaces WHERE id = $1 FOR UPDATE", [id]);
      await db.query("DELETE FROM invites WHERE space_id = $1 AND expires_at <= now()", [id]);
      const pending = await db.query<{ n: number }>("SELECT count(*)::int AS n FROM invites WHERE space_id = $1", [id]);
      if ((pending.rows[0]?.n ?? 0) >= limits.pendingInvitesPerGroup) {
        throw new ApiError(403, "quota_exceeded", `A group can have at most ${limits.pendingInvitesPerGroup} open invites`);
      }
      const { rows } = await db.query<{ expires_at: Date }>(
        `INSERT INTO invites (id, space_id, sealed_key, created_by, expires_at) VALUES ($1, $2, $3, $4, now() + interval '7 days')
         ON CONFLICT (id) DO NOTHING RETURNING expires_at`,
        [body.inviteId, id, body.sealedKey, request.caller.uid],
      );
      if (!rows[0]) throw new ApiError(409, "conflict", "That invite already exists");
      return rows[0].expires_at.getTime();
    });
    return reply.status(201).send({ inviteId: body.inviteId, expiresAt });
  });

  app.get<{ Params: { id: string } }>("/v1/groups/:id/invites", async (request) => {
    const id = uuid.parse(request.params.id);
    await requireGroupOwner(pool, id, request.caller.uid);
    const { rows } = await pool.query<{ id: string; created_at: Date; expires_at: Date }>(
      "SELECT id, created_at, expires_at FROM invites WHERE space_id = $1 AND expires_at > now() ORDER BY created_at",
      [id],
    );
    return { invites: rows.map((r) => ({ inviteId: r.id, createdAt: r.created_at.getTime(), expiresAt: r.expires_at.getTime() })) };
  });

  app.delete<{ Params: { id: string; inviteId: string } }>("/v1/groups/:id/invites/:inviteId", async (request, reply) => {
    const id = uuid.parse(request.params.id);
    const invite = inviteId.parse(request.params.inviteId);
    await requireGroupOwner(pool, id, request.caller.uid);
    const result = await pool.query("DELETE FROM invites WHERE id = $1 AND space_id = $2", [invite, id]);
    if (!result.rowCount) throw notFound();
    return reply.status(204).send();
  });

  const throttleInvites = (request: FastifyRequest) => {
    const wait = inviteLookups.take(request.caller.uid);
    if (wait > 0) throw new ApiError(429, "rate_limited", "Too many invite attempts; wait a moment", { retryAfter: wait });
  };

  app.get<{ Params: { inviteId: string } }>("/v1/invites/:inviteId", async (request) => {
    const invite = inviteId.parse(request.params.inviteId);
    throttleInvites(request);
    const { rows } = await pool.query<{
      space_id: string;
      kind: string;
      sealed_key: Buffer;
      encrypted_name: Buffer | null;
      member_count: number;
      expires_at: Date;
      owner_name: string | null;
    }>(
      `SELECT i.space_id, s.kind, i.sealed_key, s.encrypted_name, i.expires_at,
         (SELECT count(*)::int FROM space_members m WHERE m.space_id = i.space_id) AS member_count,
         (SELECT COALESCE(u.username, u.fallback_name, '') FROM users u WHERE u.uid = s.owner_uid) AS owner_name
       FROM invites i JOIN spaces s ON s.id = i.space_id WHERE i.id = $1 AND i.expires_at > now()`,
      [invite],
    );
    const row = rows[0];
    if (!row) throw new ApiError(404, "not_found", "That invite code is unknown, used or expired");
    return {
      spaceId: row.space_id,
      kind: row.kind,
      sealedKey: row.sealed_key.toString("base64"),
      encryptedName: row.kind === "group" && row.encrypted_name ? row.encrypted_name.toString("base64") : null,
      memberCount: row.member_count,
      expiresAt: row.expires_at.getTime(),
      ...(row.kind === "direct" ? { ownerName: row.owner_name } : {}),
    };
  });

  app.post<{ Params: { inviteId: string } }>("/v1/invites/:inviteId/accept", async (request, reply) => {
    const invite = inviteId.parse(request.params.inviteId);
    const body = acceptBody.parse(request.body);
    const { uid } = request.caller;
    throttleInvites(request);
    const row = await tx(pool, async (db) => {
      const { rows } = await db.query<{ space_id: string }>("SELECT space_id FROM invites WHERE id = $1 AND expires_at > now() FOR UPDATE", [invite]);
      const spaceId = rows[0]?.space_id;
      if (!spaceId) throw new ApiError(404, "not_found", "That invite code is unknown, used or expired");
      const { rows: spaceRows } = await db.query<{ kind: string; owner_uid: string }>("SELECT kind, owner_uid FROM spaces WHERE id = $1 FOR UPDATE", [spaceId]);
      const space = spaceRows[0]!;
      if (space.kind === "direct") {
        if (space.owner_uid === uid) throw new ApiError(400, "invalid", "That's your own contact code");
        await lockUsers(db, [uid, space.owner_uid]);
        if (await pairTaken(db, uid, space.owner_uid)) throw contactExists();
        const count = await db.query<{ n: number }>("SELECT count(*)::int AS n FROM space_members WHERE space_id = $1", [spaceId]);
        if ((count.rows[0]?.n ?? 0) !== 1) throw new ApiError(404, "not_found", "That invite code is unknown, used or expired");
        await requireContactRoom(db, uid);
        const [low, high] = orderedPair(uid, space.owner_uid);
        await db.query("INSERT INTO direct_pairs (space_id, uid_low, uid_high) VALUES ($1, $2, $3)", [spaceId, low, high]);
      } else {
        if (await roleIn(db, spaceId, uid)) throw new ApiError(409, "conflict", "You're already in this group");
        const count = await db.query<{ n: number }>("SELECT count(*)::int AS n FROM space_members WHERE space_id = $1", [spaceId]);
        if ((count.rows[0]?.n ?? 0) >= limits.membersPerGroup) throw new ApiError(403, "quota_exceeded", `A group can have at most ${limits.membersPerGroup} members`);
      }
      await db.query("INSERT INTO space_members (space_id, uid, role, wrapped_key) VALUES ($1, $2, 'member', $3)", [spaceId, uid, body.wrappedKey]);
      await db.query("DELETE FROM invites WHERE id = $1", [invite]);
      const { rows: spaces } = await db.query(`${SPACE_SELECT} WHERE m.uid = $1 AND s.id = $2`, [uid, spaceId]);
      return spaces[0];
    }).catch(pairConflict);
    return reply.status(201).send(spaceJson(row));
  });

  app.delete<{ Params: { id: string; uid: string } }>("/v1/groups/:id/members/:uid", async (request, reply) => {
    const id = uuid.parse(request.params.id);
    const target = request.params.uid;
    const me = request.caller.uid;
    const membership = await requireMember(pool, id, me);
    if (membership.kind !== "group") throw notFound();
    if (target === me) {
      if (membership.role === "owner") throw new ApiError(400, "invalid", "The owner can't leave; delete the group instead");
    } else if (membership.role !== "owner") {
      throw forbidden("Only the group owner can remove members");
    }
    const result = await pool.query("DELETE FROM space_members WHERE space_id = $1 AND uid = $2 AND role = 'member'", [id, target]);
    if (!result.rowCount) throw notFound();
    return reply.status(204).send();
  });

  // MARK: Contacts

  const nameOf = "COALESCE(u.username, u.fallback_name, '')";

  app.get<{ Params: { username: string } }>("/v1/users/:username", async (request) => {
    const name = username.parse(request.params.username);
    throttleInvites(request);
    const { rows } = await pool.query<{ uid: string; username: string; name: string; public_key: Buffer }>(
      `SELECT u.uid, u.username, ${nameOf} AS name, u.public_key FROM users u WHERE lower(u.username) = lower($1)`,
      [name],
    );
    const user = rows[0];
    if (!user) throw new ApiError(404, "not_found", "Nobody has that username");
    if (user.uid === request.caller.uid) throw new ApiError(400, "invalid", "That's your own username");
    return { uid: user.uid, username: user.username, name: user.name, publicKey: user.public_key.toString("base64") };
  });

  const contactRequestJson = (r: { space_id: string; uid: string; username: string | null; name: string; created_at: Date }) => ({
    spaceId: r.space_id,
    uid: r.uid,
    username: r.username,
    name: r.name,
    createdAt: r.created_at.getTime(),
  });

  app.post("/v1/contacts/requests", async (request, reply) => {
    const body = contactRequestBody.parse(request.body);
    const me = request.caller.uid;
    // It answers 404 for unknown usernames, so it's throttled like the lookup.
    throttleInvites(request);
    const row = await tx(pool, async (db) => {
      const { rows: found } = await db.query<{ uid: string }>("SELECT uid FROM users WHERE lower(username) = lower($1)", [body.username]);
      const them = found[0]?.uid;
      if (!them) throw new ApiError(404, "not_found", "Nobody has that username");
      if (them === me) throw new ApiError(400, "invalid", "You can't add yourself");
      await lockUsers(db, [me, them]);
      if (await pairTaken(db, me, them)) throw contactExists();
      const outgoing = await db.query<{ n: number }>("SELECT count(*)::int AS n FROM contact_requests WHERE requester = $1", [me]);
      if ((outgoing.rows[0]?.n ?? 0) >= limits.pendingContactRequests) {
        throw new ApiError(403, "quota_exceeded", `You can have at most ${limits.pendingContactRequests} pending requests`);
      }
      await requireContactRoom(db, me);
      await requireContactRoom(db, them, "They can't take more contacts");
      await db.query("INSERT INTO spaces (id, kind, owner_uid) VALUES ($1, 'direct', $2)", [body.spaceId, me]);
      await db.query("INSERT INTO space_members (space_id, uid, role, wrapped_key) VALUES ($1, $2, 'owner', $3)", [body.spaceId, me, body.wrappedKey]);
      const [low, high] = orderedPair(me, them);
      await db.query("INSERT INTO direct_pairs (space_id, uid_low, uid_high) VALUES ($1, $2, $3)", [body.spaceId, low, high]);
      const { rows } = await db.query(
        `WITH r AS (
           INSERT INTO contact_requests (space_id, requester, recipient, recipient_wrapped_key) VALUES ($1, $2, $3, $4) RETURNING *)
         SELECT r.space_id, u.uid, u.username, ${nameOf} AS name, r.created_at FROM r JOIN users u ON u.uid = r.recipient`,
        [body.spaceId, me, them, body.recipientWrappedKey],
      );
      return rows[0];
    }).catch(pairConflict);
    return reply.status(201).send(contactRequestJson(row));
  });

  app.get("/v1/contacts/requests", async (request) => {
    const me = request.caller.uid;
    const list = async (mine: "requester" | "recipient", theirs: "requester" | "recipient") => {
      const { rows } = await pool.query(
        `SELECT r.space_id, u.uid, u.username, ${nameOf} AS name, r.created_at
         FROM contact_requests r JOIN users u ON u.uid = r.${theirs} WHERE r.${mine} = $1 ORDER BY r.created_at DESC, r.space_id`,
        [me],
      );
      return rows.map(contactRequestJson);
    };
    return { incoming: await list("recipient", "requester"), outgoing: await list("requester", "recipient") };
  });

  app.post<{ Params: { spaceId: string } }>("/v1/contacts/requests/:spaceId/accept", async (request, reply) => {
    const spaceId = uuid.parse(request.params.spaceId);
    const me = request.caller.uid;
    const row = await tx(pool, async (db) => {
      // The space row first, like every other writer to it.
      await db.query("SELECT 1 FROM spaces WHERE id = $1 FOR UPDATE", [spaceId]);
      const { rows: pending } = await db.query<{ recipient_wrapped_key: Buffer }>(
        "SELECT recipient_wrapped_key FROM contact_requests WHERE space_id = $1 AND recipient = $2 FOR UPDATE",
        [spaceId, me],
      );
      if (!pending[0]) throw notFound();
      await db.query("INSERT INTO space_members (space_id, uid, role, wrapped_key) VALUES ($1, $2, 'member', $3)", [
        spaceId,
        me,
        pending[0].recipient_wrapped_key,
      ]);
      await db.query("DELETE FROM contact_requests WHERE space_id = $1", [spaceId]);
      const { rows } = await db.query(`${SPACE_SELECT} WHERE m.uid = $1 AND s.id = $2`, [me, spaceId]);
      return rows[0];
    });
    return reply.status(201).send(spaceJson(row));
  });

  /** Deletes a direct space with everything in it, if `allowed` (run under the space lock) says so; 404 otherwise. */
  const deleteDirectSpace = async (spaceId: string, request: FastifyRequest, allowed: (db: Queryable) => Promise<boolean>) => {
    const paths = await tx(pool, async (db) => {
      const locked = await db.query("SELECT 1 FROM spaces WHERE id = $1 AND kind = 'direct' FOR UPDATE", [spaceId]);
      if (!locked.rowCount || !(await allowed(db))) throw notFound();
      const paths = await blobPathsOfSpaces(db, [spaceId]);
      await db.query("DELETE FROM spaces WHERE id = $1", [spaceId]);
      return paths;
    });
    await deleteObjects(paths, request);
  };

  app.delete<{ Params: { spaceId: string } }>("/v1/contacts/requests/:spaceId", async (request, reply) => {
    const spaceId = uuid.parse(request.params.spaceId);
    const me = request.caller.uid;
    await deleteDirectSpace(spaceId, request, async (db) => {
      const { rowCount } = await db.query("SELECT 1 FROM contact_requests WHERE space_id = $1 AND (requester = $2 OR recipient = $2)", [spaceId, me]);
      return Boolean(rowCount);
    });
    return reply.status(204).send();
  });

  app.post("/v1/contacts/invites", async (request, reply) => {
    const body = contactInviteBody.parse(request.body);
    const me = request.caller.uid;
    const created = await tx(pool, async (db) => {
      await lockUsers(db, [me]);
      const open = await db.query<{ n: number }>(
        `SELECT count(*)::int AS n FROM invites i JOIN spaces s ON s.id = i.space_id
         WHERE i.created_by = $1 AND s.kind = 'direct' AND i.expires_at > now()`,
        [me],
      );
      if ((open.rows[0]?.n ?? 0) >= limits.contactCodesPerUser) {
        throw new ApiError(403, "quota_exceeded", `You can have at most ${limits.contactCodesPerUser} open contact codes`);
      }
      await requireContactRoom(db, me);
      await db.query("INSERT INTO spaces (id, kind, owner_uid) VALUES ($1, 'direct', $2)", [body.spaceId, me]);
      await db.query("INSERT INTO space_members (space_id, uid, role, wrapped_key) VALUES ($1, $2, 'owner', $3)", [body.spaceId, me, body.wrappedKey]);
      const { rows } = await db.query<{ expires_at: Date }>(
        `INSERT INTO invites (id, space_id, sealed_key, created_by, expires_at) VALUES ($1, $2, $3, $4, now() + interval '7 days') RETURNING expires_at`,
        [body.inviteId, body.spaceId, body.sealedKey, me],
      );
      return { spaceId: body.spaceId, inviteId: body.inviteId, expiresAt: rows[0]!.expires_at.getTime() };
    }).catch(pairConflict);
    return reply.status(201).send(created);
  });

  app.get("/v1/contacts/invites", async (request) => {
    const { rows } = await pool.query<{ space_id: string; id: string; created_at: Date; expires_at: Date }>(
      `SELECT i.space_id, i.id, i.created_at, i.expires_at FROM invites i JOIN spaces s ON s.id = i.space_id
       WHERE i.created_by = $1 AND s.kind = 'direct' AND i.expires_at > now() ORDER BY i.created_at`,
      [request.caller.uid],
    );
    return {
      invites: rows.map((r) => ({ spaceId: r.space_id, inviteId: r.id, createdAt: r.created_at.getTime(), expiresAt: r.expires_at.getTime() })),
    };
  });

  app.delete<{ Params: { inviteId: string } }>("/v1/contacts/invites/:inviteId", async (request, reply) => {
    const invite = inviteId.parse(request.params.inviteId);
    const { rows } = await pool.query<{ space_id: string }>(
      "SELECT i.space_id FROM invites i JOIN spaces s ON s.id = i.space_id WHERE i.id = $1 AND i.created_by = $2 AND s.kind = 'direct'",
      [invite, request.caller.uid],
    );
    if (!rows[0]) throw notFound();
    const spaceId = rows[0].space_id;
    // The code's space never got a second member (accepting consumes the code), so it goes with it.
    await deleteDirectSpace(spaceId, request, async (db) => {
      const still = await db.query("SELECT 1 FROM invites WHERE id = $1", [invite]);
      const members = await db.query<{ n: number }>("SELECT count(*)::int AS n FROM space_members WHERE space_id = $1", [spaceId]);
      return Boolean(still.rowCount) && members.rows[0]!.n < 2;
    });
    return reply.status(204).send();
  });

  app.delete<{ Params: { spaceId: string } }>("/v1/contacts/:spaceId", async (request, reply) => {
    const spaceId = uuid.parse(request.params.spaceId);
    const me = request.caller.uid;
    await deleteDirectSpace(spaceId, request, async (db) => Boolean(await roleIn(db, spaceId, me)));
    return reply.status(204).send();
  });

  // MARK: Authenticators

  app.post("/v1/authenticators", async (request, reply) => {
    const body = authenticatorBody.parse(request.body);
    const { uid } = request.caller;
    const row = await tx(pool, async (db) => {
      await lockUsers(db, [uid]);
      const owned = await db.query<{ n: number }>("SELECT count(*)::int AS n FROM spaces WHERE owner_uid = $1 AND kind = 'authenticator'", [uid]);
      if ((owned.rows[0]?.n ?? 0) >= limits.authenticatorsPerUser) {
        throw new ApiError(403, "quota_exceeded", `You can have at most ${limits.authenticatorsPerUser} authenticators`);
      }
      await db.query("INSERT INTO spaces (id, kind, owner_uid) VALUES ($1, 'authenticator', $2)", [body.id, uid]);
      await db.query("INSERT INTO space_members (space_id, uid, role, wrapped_key) VALUES ($1, $2, 'owner', $3)", [body.id, uid, body.wrappedKey]);
      const { rows } = await db.query(`${SPACE_SELECT} WHERE m.uid = $1 AND s.id = $2`, [uid, body.id]);
      return rows[0];
    }).catch((error: { code?: string }) => {
      if (error.code === "23505") throw new ApiError(409, "conflict", "That id is already taken");
      throw error;
    });
    return reply.status(201).send(spaceJson(row));
  });

  /** 404 unless it's an authenticator the caller is in (only ever its owner); with `lock`, holds the space row. */
  const requireOwnedAuthenticator = async (db: Queryable, id: string, uid: string, lock = false) => {
    const membership = await requireMember(db, id, uid, lock);
    if (membership.kind !== "authenticator") throw notFound();
    requireAuthenticatorOwner(membership);
  };

  app.delete<{ Params: { id: string } }>("/v1/authenticators/:id", async (request, reply) => {
    const id = uuid.parse(request.params.id);
    const paths = await tx(pool, async (db) => {
      await requireOwnedAuthenticator(db, id, request.caller.uid, true);
      const paths = await blobPathsOfSpaces(db, [id]);
      // Cascades to the item and every share.
      await db.query("DELETE FROM spaces WHERE id = $1", [id]);
      return paths;
    });
    await deleteObjects(paths, request);
    return reply.status(204).send();
  });

  app.get<{ Params: { uid: string } }>("/v1/users/id/:uid", async (request) => {
    const target = uuid.parse(request.params.uid);
    throttleInvites(request);
    // Only people the caller already knows: nobody can collect public keys or usernames by uid.
    if (!(await related(pool, request.caller.uid, target))) throw notFound();
    const { rows } = await pool.query<{ uid: string; username: string | null; name: string; public_key: Buffer }>(
      `SELECT u.uid, u.username, ${nameOf} AS name, u.public_key FROM users u WHERE u.uid = $1`,
      [target],
    );
    const user = rows[0];
    if (!user) throw notFound();
    return { uid: user.uid, username: user.username, name: user.name, publicKey: user.public_key.toString("base64") };
  });

  app.get<{ Params: { id: string } }>("/v1/authenticators/:id/shares", async (request) => {
    const id = uuid.parse(request.params.id);
    await requireOwnedAuthenticator(pool, id, request.caller.uid);
    const { rows } = await pool.query<{ uid: string; username: string | null; name: string; codes_until: string | null; created_at: Date }>(
      `SELECT u.uid, u.username, ${nameOf} AS name, a.codes_until, a.created_at
       FROM authenticator_shares a JOIN users u ON u.uid = a.recipient_uid WHERE a.space_id = $1 ORDER BY a.created_at, a.recipient_uid`,
      [id],
    );
    return {
      shares: rows.map((r) => ({
        uid: r.uid,
        username: r.username,
        name: r.name,
        codesUntil: r.codes_until === null ? null : Number(r.codes_until),
        createdAt: r.created_at.getTime(),
      })),
    };
  });

  app.put<{ Params: { id: string; uid: string } }>("/v1/authenticators/:id/shares/:uid", async (request) => {
    const id = uuid.parse(request.params.id);
    const target = uuid.parse(request.params.uid);
    const body = codesBody.parse(request.body);
    const me = request.caller.uid;
    if (body.codesUntil > Date.now() + MAX_CODES_AHEAD_MS) throw new ApiError(400, "invalid", "codesUntil is more than 25 hours ahead");
    await tx(pool, async (db) => {
      await requireOwnedAuthenticator(db, id, me, true);
      if (target === me) throw new ApiError(400, "invalid", "You can't share with yourself");
      const updated = await db.query(
        "UPDATE authenticator_shares SET codes_until = $3, sealed_codes = $4, updated_at = now() WHERE space_id = $1 AND recipient_uid = $2",
        [id, target, body.codesUntil, body.sealedCodes],
      );
      if (updated.rowCount) return;
      await lockUsers(db, [target]);
      if (!(await related(db, me, target))) throw forbidden("You can only share with your contacts and people in your groups");
      const shares = await db.query<{ n: number }>("SELECT count(*)::int AS n FROM authenticator_shares WHERE space_id = $1", [id]);
      if ((shares.rows[0]?.n ?? 0) >= limits.sharesPerAuthenticator) {
        throw new ApiError(403, "quota_exceeded", `An authenticator can be shared with at most ${limits.sharesPerAuthenticator} people`);
      }
      const theirs = await db.query<{ n: number }>("SELECT count(*)::int AS n FROM authenticator_shares WHERE recipient_uid = $1", [target]);
      if ((theirs.rows[0]?.n ?? 0) >= limits.sharedAuthenticatorsPerUser) throw new ApiError(403, "quota_exceeded", "They can't take more shared authenticators");
      await db.query("INSERT INTO authenticator_shares (space_id, recipient_uid, codes_until, sealed_codes) VALUES ($1, $2, $3, $4)", [
        id,
        target,
        body.codesUntil,
        body.sealedCodes,
      ]);
    });
    return {};
  });

  app.delete<{ Params: { id: string; uid: string } }>("/v1/authenticators/:id/shares/:uid", async (request, reply) => {
    const id = uuid.parse(request.params.id);
    const target = uuid.parse(request.params.uid);
    const me = request.caller.uid;
    await tx(pool, async (db) => {
      const { rows } = await db.query<{ owner_uid: string }>("SELECT owner_uid FROM spaces WHERE id = $1 AND kind = 'authenticator' FOR NO KEY UPDATE", [id]);
      const space = rows[0];
      // The owner removes anyone; a recipient only leaves. Everyone else learns nothing.
      if (!space || (space.owner_uid !== me && target !== me)) throw notFound();
      const removed = await db.query("DELETE FROM authenticator_shares WHERE space_id = $1 AND recipient_uid = $2", [id, target]);
      if (!removed.rowCount) throw notFound();
    });
    return reply.status(204).send();
  });

  app.get("/v1/shared-codes", async (request) => {
    const { rows } = await pool.query<{
      space_id: string;
      owner_uid: string;
      owner_name: string;
      codes_until: string | null;
      sealed_codes: Buffer | null;
      updated_at: Date;
    }>(
      `SELECT a.space_id, s.owner_uid, ${nameOf} AS owner_name, a.codes_until, a.sealed_codes, a.updated_at
       FROM authenticator_shares a JOIN spaces s ON s.id = a.space_id JOIN users u ON u.uid = s.owner_uid
       WHERE a.recipient_uid = $1 ORDER BY a.created_at, a.space_id`,
      [request.caller.uid],
    );
    return {
      shared: rows.map((r) => ({
        spaceId: r.space_id,
        ownerUid: r.owner_uid,
        ownerName: r.owner_name,
        codesUntil: r.codes_until === null ? null : Number(r.codes_until),
        sealedCodes: r.sealed_codes ? r.sealed_codes.toString("base64") : null,
        updatedAt: r.updated_at.getTime(),
      })),
    };
  });

  app.post<{ Params: { id: string } }>("/v1/authenticators/:id/transfer", async (request, reply) => {
    const id = uuid.parse(request.params.id);
    const body = transferBody.parse(request.body);
    const me = request.caller.uid;
    await tx(pool, async (db) => {
      await requireOwnedAuthenticator(db, id, me, true);
      const share = await db.query("DELETE FROM authenticator_shares WHERE space_id = $1 AND recipient_uid = $2", [id, body.uid]);
      if (!share.rowCount) throw new ApiError(400, "invalid", "Share it with them first");
      await lockUsers(db, [me, body.uid]);
      const owned = await db.query<{ n: number }>("SELECT count(*)::int AS n FROM spaces WHERE owner_uid = $1 AND kind = 'authenticator'", [body.uid]);
      if ((owned.rows[0]?.n ?? 0) >= limits.authenticatorsPerUser) throw new ApiError(403, "quota_exceeded", "They can't own more authenticators");
      const mine = await db.query<{ n: number }>("SELECT count(*)::int AS n FROM authenticator_shares WHERE recipient_uid = $1", [me]);
      if ((mine.rows[0]?.n ?? 0) >= limits.sharedAuthenticatorsPerUser) {
        throw new ApiError(403, "quota_exceeded", `You can have at most ${limits.sharedAuthenticatorsPerUser} authenticators shared with you`);
      }
      // The new owner becomes the only member; the item (and its storage) is theirs from now on.
      await db.query("DELETE FROM space_members WHERE space_id = $1", [id]);
      await db.query("INSERT INTO space_members (space_id, uid, role, wrapped_key) VALUES ($1, $2, 'owner', $3)", [id, body.uid, body.wrappedKey]);
      await db.query("UPDATE spaces SET owner_uid = $2 WHERE id = $1", [id, body.uid]);
      await db.query("UPDATE items SET author_uid = $2 WHERE space_id = $1", [id, body.uid]);
      // The old owner keeps getting codes once the new owner's devices top this up.
      await db.query("INSERT INTO authenticator_shares (space_id, recipient_uid) VALUES ($1, $2)", [id, me]);
    });
    return reply.status(204).send();
  });

  // MARK: Items

  /** Drops tombstones older than the retention window, at most hourly per space, and raises the reset horizon. */
  const purgeTombstones = async (spaceId: string) => {
    const now = Date.now();
    if (now - (lastPurge.get(spaceId) ?? 0) < 3_600_000) return;
    lastPurge.set(spaceId, now);
    await pool.query(
      `WITH gone AS (
         DELETE FROM items WHERE space_id = $1 AND deleted IS NOT NULL AND deleted_at < now() - make_interval(days => $2)
         RETURNING seq)
       UPDATE spaces SET purged_seq = GREATEST(purged_seq, (SELECT max(seq) FROM gone)) WHERE id = $1 AND EXISTS (SELECT 1 FROM gone)`,
      [spaceId, limits.tombstoneDays],
    );
  };

  app.get<{ Params: { id: string } }>("/v1/spaces/:id/changes", async (request) => {
    const id = uuid.parse(request.params.id);
    const query = changesQuery.parse(request.query);
    const membership = await requireMember(pool, id, request.caller.uid);
    requireAuthenticatorOwner(membership);
    // Without Secrets a group's secrets don't exist for the caller: no rows, not even tombstones.
    const hideSecrets = !canSeeSecrets(membership);
    await purgeTombstones(id);
    // One snapshot for the horizon and the page, so a purge in between can't hide tombstones from this cursor.
    return tx(pool, async (db) => {
      await db.query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY");
      const space = await db.query<{ purged_seq: number }>("SELECT purged_seq FROM spaces WHERE id = $1", [id]);
      if (!query.full && query.since > 0 && query.since < (space.rows[0]?.purged_seq ?? 0)) {
        return { items: [], nextSince: 0, hasMore: false, resetRequired: true };
      }
      const { rows } = await db.query<ItemRow>(`SELECT ${ITEM_COLUMNS} FROM items WHERE space_id = $1 AND seq > $2 AND NOT ($4 AND category = 'secret') ORDER BY seq LIMIT $3`,
        [id, query.since, query.limit + 1, hideSecrets],
      );
      const hasMore = rows.length > query.limit;
      const page = rows.slice(0, query.limit);
      return { items: page.map(itemJson), nextSince: page.at(-1)?.seq ?? query.since, hasMore, resetRequired: false };
    });
  });

  app.put<{ Params: { id: string; itemId: string } }>("/v1/spaces/:id/items/:itemId", async (request, reply) => {
    const spaceId = uuid.parse(request.params.id);
    const itemId = uuid.parse(request.params.itemId);
    const body = z
      .object({ category, sortAt: millis, updatedAt: millis, ciphertext: b64(limits.itemBytes), blobIds: z.array(uuid).max(12).default([]) })
      .parse(request.body);
    const uid = request.caller.uid;
    if (body.ciphertext.length === 0) throw new ApiError(400, "invalid", "ciphertext is empty");
    refuseClockSkew(body.sortAt, body.updatedAt);

    const outcome = await tx(pool, async (db) => {
      const membership = await requireMember(db, spaceId, uid, true);
      requireAuthenticatorOwner(membership);
      if (!canSend(membership)) throw sendNotAllowed();
      if (body.category === "secret" && !canSeeSecrets(membership)) throw noSecrets();
      // An authenticator holds its `otp` item and nothing else; `otp` lives nowhere else.
      if ((membership.kind === "authenticator") !== (body.category === "otp")) {
        throw new ApiError(400, "invalid", "otp items go in authenticators, and authenticators hold only otp items");
      }
      // Origins (Auth's sites edited by hand) are personal: only the personal space holds them.
      if (body.category === "origin" && membership.kind !== "personal") {
        throw new ApiError(400, "invalid", "origin items go in the personal space");
      }
      await requireContactEstablished(db, spaceId, membership);
      const { rows: current } = await db.query<ItemRow>(`SELECT ${ITEM_COLUMNS} FROM items WHERE space_id = $1 AND id = $2 FOR UPDATE`, [spaceId, itemId]);
      const existing = current[0];
      if (existing?.category === "secret" && !canSeeSecrets(membership)) throw noSecrets();
      if (existing) requireItemWriter(membership, existing, uid);
      if (existing && existing.updated_at > body.updatedAt) return { conflict: existing };

      const blobIds = [...new Set(body.blobIds)];
      if (blobIds.length) {
        const found = await db.query("SELECT id FROM blobs WHERE space_id = $1 AND id = ANY($2::uuid[])", [spaceId, blobIds]);
        if (found.rowCount !== blobIds.length) throw new ApiError(400, "invalid", "Upload the item's blobs first");
      }

      const wasLiveNonHistory = existing && !existing.deleted && existing.category !== "history";
      if (body.category !== "history" && !wasLiveNonHistory) {
        const count = await db.query<{ n: number }>(
          "SELECT count(*)::int AS n FROM items WHERE space_id = $1 AND deleted IS NULL AND category <> 'history'",
          [spaceId],
        );
        const n = count.rows[0]?.n ?? 0;
        if (membership.kind === "authenticator" && n >= 1) throw new ApiError(403, "quota_exceeded", "An authenticator holds one item");
        if (n >= limits.nonHistoryPerSpace) {
          throw new ApiError(403, "quota_exceeded", `A space can hold at most ${limits.nonHistoryPerSpace} saved items, folders, snippets and secrets`);
        }
      }

      const reclaimed = existing && !existing.deleted && existing.author_uid === uid ? existing.size : 0;
      if ((await bytesUsed(db, uid)) - reclaimed + body.ciphertext.length > limits.userBytes) {
        throw new ApiError(403, "quota_exceeded", "Your sync storage is full");
      }
      const wasLive = existing && !existing.deleted;
      const replaced = wasLive ? existing.size : 0;
      if (isShared(membership.kind)) {
        if (!wasLive) {
          // Live items once this one is in and history is trimmed back to its cap.
          const { rows: live } = await db.query<{ history: number; other: number }>(
            `SELECT count(*) FILTER (WHERE category = 'history')::int AS history, count(*) FILTER (WHERE category <> 'history')::int AS other
             FROM items WHERE space_id = $1 AND deleted IS NULL`,
            [spaceId],
          );
          const isHistory = body.category === "history";
          const after = live[0]!.other + (isHistory ? 0 : 1) + Math.min(live[0]!.history + (isHistory ? 1 : 0), limits.historyPerSpace);
          if (after > limits.groupItems) throw groupFull(`A shared space can hold at most ${limits.groupItems} items`);
        }
        if ((await bytesStored(db, spaceId)) - replaced + body.ciphertext.length > limits.groupBytes) throw groupFull("This space's sync storage is full");
      }
      if ((await serverBytes(db)) - replaced + body.ciphertext.length > limits.totalBytes) throw serverFull();

      const { rows: saved } = await db.query<{ seq: number }>(
        `INSERT INTO items (space_id, id, category, sort_at, updated_at, ciphertext, blob_ids, size, author_uid)
         VALUES ($1, $2, $3, $4, $5, $6, $7::uuid[], $8, $9)
         ON CONFLICT (space_id, id) DO UPDATE SET
           seq = nextval('item_seq'), category = EXCLUDED.category, sort_at = EXCLUDED.sort_at, updated_at = EXCLUDED.updated_at,
           deleted = NULL, deleted_at = NULL, ciphertext = EXCLUDED.ciphertext, blob_ids = EXCLUDED.blob_ids,
           size = EXCLUDED.size, author_uid = EXCLUDED.author_uid
         RETURNING seq`,
        [spaceId, itemId, body.category, body.sortAt, body.updatedAt, body.ciphertext, blobIds, body.ciphertext.length, uid],
      );
      addServerBytes(body.ciphertext.length - replaced);

      const dropped = (existing?.blob_ids ?? []).filter((b) => !blobIds.includes(b));
      const paths = await dropBlobs(db, spaceId, dropped);

      let trimmed: string[] = [];
      if (body.category === "history") {
        const { rows: doomed } = await db.query<{ id: string; blob_ids: string[] }>(
          `WITH doomed AS (
             SELECT id, blob_ids FROM items
             WHERE space_id = $1 AND category = 'history' AND deleted IS NULL
             ORDER BY sort_at DESC, id DESC OFFSET $2 FOR UPDATE),
           gone AS (
             UPDATE items i SET seq = nextval('item_seq'), deleted = 'trimmed', deleted_at = now(),
               ciphertext = NULL, blob_ids = '{}', size = 0
             FROM doomed d WHERE i.space_id = $1 AND i.id = d.id)
           SELECT id, blob_ids FROM doomed`,
          [spaceId, limits.historyPerSpace],
        );
        trimmed = doomed.map((d) => d.id);
        paths.push(
          ...(await dropBlobs(
            db,
            spaceId,
            doomed.flatMap((d) => d.blob_ids),
          )),
        );
      }
      // News for the other devices: a clip new to the space, or copied again (its sortAt moved on).
      const fresh = !wasLive || !existing || body.sortAt > Number(existing.sort_at);
      return { seq: saved[0]!.seq, trimmed, paths, fresh };
    });

    if ("conflict" in outcome) {
      return reply.status(409).send({ error: "conflict", message: "A newer version exists", current: itemJson(outcome.conflict!) });
    }
    await deleteObjects(outcome.paths, request);
    if (outcome.fresh && !outcome.trimmed.includes(itemId)) {
      push?.itemWritten({ spaceId, itemId, category: body.category, sortAt: body.sortAt, updatedAt: body.updatedAt, ciphertext: body.ciphertext,
        writer: { uid, sessionId: request.caller.sessionId } });
    }
    return { seq: outcome.seq, trimmed: outcome.trimmed };
  });

  app.delete<{ Params: { id: string; itemId: string } }>("/v1/spaces/:id/items/:itemId", async (request, reply) => {
    const spaceId = uuid.parse(request.params.id);
    const itemId = uuid.parse(request.params.itemId);
    const { updatedAt } = deleteQuery.parse(request.query);
    refuseClockSkew(updatedAt);
    const outcome = await tx(pool, async (db) => {
      const membership = await requireMember(db, spaceId, request.caller.uid, true);
      requireAuthenticatorOwner(membership);
      const { rows } = await db.query<ItemRow>(`SELECT ${ITEM_COLUMNS} FROM items WHERE space_id = $1 AND id = $2 FOR UPDATE`, [spaceId, itemId]);
      const existing = rows[0];
      if (!existing) return { seq: 0, paths: [] as string[] };
      // Before the idempotent no-op below, so not even a secret's tombstone is touched without Secrets.
      if (existing.category === "secret" && !canSeeSecrets(membership)) throw noSecrets();
      // Deleting what's already deleted changes nothing, so it stays idempotent for everyone.
      if (existing.deleted === "user") return { seq: existing.seq, paths: [] as string[] };
      requireItemWriter(membership, existing, request.caller.uid);
      if (!existing.deleted && existing.updated_at > updatedAt) return { conflict: existing };
      const { rows: saved } = await db.query<{ seq: number }>(
        `UPDATE items SET seq = nextval('item_seq'), deleted = 'user', deleted_at = now(), updated_at = GREATEST(updated_at, $3),
           ciphertext = NULL, blob_ids = '{}', size = 0
         WHERE space_id = $1 AND id = $2 RETURNING seq`,
        [spaceId, itemId, updatedAt],
      );
      return { seq: saved[0]!.seq, paths: await dropBlobs(db, spaceId, existing.blob_ids) };
    });
    if ("conflict" in outcome) {
      return reply.status(409).send({ error: "conflict", message: "The item changed after you deleted it", current: itemJson(outcome.conflict!) });
    }
    await deleteObjects(outcome.paths, request);
    return { seq: outcome.seq };
  });

  // MARK: Blobs

  /** Drops this user's blobs that no live item references a day after upload, at most hourly per user. */
  const sweepUnusedBlobs = async (uid: string, request: FastifyRequest) => {
    const now = Date.now();
    if (now - (lastBlobSweep.get(uid) ?? 0) < 3_600_000) return;
    lastBlobSweep.set(uid, now);
    const { rows } = await pool.query<{ space_id: string; id: string }>(
      `DELETE FROM blobs b WHERE b.owner_uid = $1 AND b.created_at < now() - interval '24 hours'
         AND NOT EXISTS (SELECT 1 FROM items i WHERE i.space_id = b.space_id AND b.id = ANY(i.blob_ids) AND i.deleted IS NULL)
       RETURNING b.space_id, b.id`,
      [uid],
    );
    await deleteObjects(
      rows.map((r) => blobPath(r.space_id, r.id)),
      request,
    );
  };

  app.post<{ Params: { id: string } }>("/v1/spaces/:id/blobs", async (request) => {
    const spaceId = uuid.parse(request.params.id);
    const body = blobBody.parse(request.body);
    const uid = request.caller.uid;
    if (body.size > limits.blobBytes) throw new ApiError(413, "too_large", `Blobs can be at most ${limits.blobBytes} bytes`);
    await sweepUnusedBlobs(uid, request);
    await tx(pool, async (db) => {
      const membership = await requireMember(db, spaceId, uid, true);
      if (membership.kind === "authenticator") throw forbidden("Authenticators have no blobs");
      if (!canSend(membership)) throw sendNotAllowed();
      await requireContactEstablished(db, spaceId, membership);
      const { rows } = await db.query<{ size: number; owner_uid: string | null }>("SELECT size, owner_uid FROM blobs WHERE space_id = $1 AND id = $2", [
        spaceId,
        body.id,
      ]);
      const existing = rows[0];
      // Re-requesting the URL for your own pending upload is fine (e.g. after a failed PUT), but not
      // once an item uses the blob: that URL could replace content other members already trust.
      if (existing) {
        if (existing.owner_uid !== uid || existing.size !== body.size) throw new ApiError(409, "conflict", "That blob id is taken");
        const used = await db.query("SELECT 1 FROM items WHERE space_id = $1 AND $2 = ANY(blob_ids) LIMIT 1", [spaceId, body.id]);
        if (used.rowCount) throw new ApiError(409, "conflict", "That blob is already uploaded");
        return;
      }
      if ((await bytesUsed(db, uid)) + body.size > limits.userBytes) throw new ApiError(403, "quota_exceeded", "Your sync storage is full");
      if (isShared(membership.kind) && (await bytesStored(db, spaceId)) + body.size > limits.groupBytes) throw groupFull("This space's sync storage is full");
      if ((await serverBytes(db)) + body.size > limits.totalBytes) throw serverFull();
      await db.query("INSERT INTO blobs (space_id, id, size, owner_uid) VALUES ($1, $2, $3, $4)", [spaceId, body.id, body.size, uid]);
      addServerBytes(body.size);
    });
    const signed = await storage.signedPutUrl(blobPath(spaceId, body.id), body.size, { ifGenerationMatch: body.ifGenerationMatch === true });
    return { url: signed.url, method: "PUT", headers: signed.headers, expiresAt: signed.expiresAt };
  });

  app.get<{ Params: { id: string; blobId: string } }>("/v1/spaces/:id/blobs/:blobId", async (request) => {
    const spaceId = uuid.parse(request.params.id);
    const blobId = uuid.parse(request.params.blobId);
    requireAuthenticatorOwner(await requireMember(pool, spaceId, request.caller.uid));
    const found = await pool.query("SELECT 1 FROM blobs WHERE space_id = $1 AND id = $2", [spaceId, blobId]);
    if (!found.rowCount) throw notFound();
    return storage.signedGetUrl(blobPath(spaceId, blobId));
  });

  const error = (status: number, code: string, message: string, extra?: Record<string, unknown>) => new ApiError(status, code, message, extra);
  const passwordless = registerPasswordless(app, {
    pool,
    limits,
    keys,
    feature,
    google: deps.google,
    origin: deps.origin,
    mailer: deps.mailer,
    serverKey,
    error,
    geoOf,
    throttleAuth,
    signupInvite,
    startSession,
    accountJson: accountJson as (row: never) => unknown,
    checkPassword: async (uid, key) => (await checkAuthKey(pool, { uid }, key)) !== null,
    schemas: { uuid, email, username, sealed, publicKey, authKey, inviteId },
  });
  registerOrigin(app, {
    pool,
    origin: deps.origin,
    error,
    throttleAuth,
    startSession,
    geoOf,
    accountJson: accountJson as (row: never) => unknown,
    passwordless,
  });

  registerShares(app, { pool, limits, error, b64 });

  return app;
}

/** Equal for equal heads, whatever order Postgres aggregated them in. */
function headsRevision(value: { heads: Record<string, number>; spaces: string; codes: string; contacts: string; security: string }): string {
  const heads = Object.keys(value.heads).sort().map((id) => `${id}=${value.heads[id]}`).join(",");
  return createHash("md5").update([heads, value.spaces, value.codes, value.contacts, value.security].join("|")).digest("hex");
}
