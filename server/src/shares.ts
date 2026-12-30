// Share links (docs/features/sharing.md → Share links): a device uploads one item sealed with a key
// that only the link's fragment carries, and anyone with the link opens it on the share page. The
// server stores ciphertext it can't read. Registered by buildApp, which hands over its error type.
import { randomBytes } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { join } from "node:path";
import type { FastifyInstance, FastifyReply, FastifyRequest } from "fastify";
import { z } from "zod";
import type { Db } from "./db.js";
import { tx } from "./db.js";
import type { Limits } from "./config.js";
import { RateLimiter } from "./rateLimit.js";

/** `0x01 ‖ nonce(12) ‖ … ‖ tag(16)`: what AEAD adds to the plaintext. */
export const AEAD_OVERHEAD = 29;
const AEAD_VERSION = 0x01;
const MINUTE_MS = 60 * 1000;
const DAY_MS = 24 * 60 * MINUTE_MS;
/** Rows outlive their expiry this long so the page can tell "expired" and "opened" from "not found". */
const KEEP_DAYS = 7;
const SWEEP_EVERY_MS = 10 * MINUTE_MS;
const SHARE_ID = /^[A-Za-z0-9_-]{22}$/;

/** Only GET /v1/shares/<id> is public: opening needs the link, not a session. Creating does. */
export const isPublicShareOpen = (method: string, path: string) => method === "GET" && /^\/v1\/shares\/[^/]+$/.test(path);

export interface ShareDeps {
  pool: Db;
  limits: Limits;
  error: (status: number, code: string, message: string, extra?: Record<string, unknown>) => Error;
  /** buildApp's base64 schema (decodes to a Buffer). */
  b64: (maxBytes: number) => z.ZodType<Buffer, string>;
}

// MARK: The page

// src/shares.ts under tsx, dist/src/shares.js when built: public/ sits at the package root.
const publicDir = ["../public", "../../public"].map((p) => fileURLToPath(new URL(p, import.meta.url))).find((p) => existsSync(p))!;

const PAGE_HEADERS = {
  "content-security-policy":
    "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' blob: data:; font-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  "referrer-policy": "no-referrer",
  "cache-control": "no-store",
  "x-content-type-options": "nosniff",
  "x-robots-tag": "noindex",
};

const PAGE_FILES = {
  "share.html": "text/html; charset=utf-8",
  "share.css": "text/css; charset=utf-8",
  "share.js": "text/javascript; charset=utf-8",
  "share-crypto.js": "text/javascript; charset=utf-8",
  "fonts/barlow-600.woff2": "font/woff2",
  "fonts/barlow-700.woff2": "font/woff2",
} as const;

type PageFile = keyof typeof PAGE_FILES;

/** Read once at startup: small files that never change while the server runs. */
function loadPage(): Map<PageFile, Buffer> {
  return new Map((Object.keys(PAGE_FILES) as PageFile[]).map((name) => [name, readFileSync(join(publicDir, name))]));
}

function registerPage(app: FastifyInstance) {
  const files = loadPage();
  const serve = (name: PageFile) => async (_request: FastifyRequest, reply: FastifyReply) =>
    reply.headers(PAGE_HEADERS).type(PAGE_FILES[name]).send(files.get(name));
  // Fastify matches these static paths before the /s/:id parameter.
  for (const name of files.keys()) if (name !== "share.html") app.get(`/s/${name}`, serve(name));
  app.get("/s/:id", serve("share.html"));
}

// MARK: API

interface ShareRow {
  kind: "text" | "file";
  ciphertext: Buffer | null;
  one_time: boolean;
  expires_at: Date;
  opened_at: Date | null;
  expired: boolean;
}

export function registerShares(app: FastifyInstance, deps: ShareDeps) {
  const { pool, limits, error } = deps;
  const opens = new RateLimiter(limits.shareOpensPerMinute);
  const notFound = () => error(404, "not_found", "Not found");
  let lastSweep = 0;

  const expiresIn = (n: z.ZodNumber) => n.int().min(MINUTE_MS).max(7 * DAY_MS).default(DAY_MS);
  // Bounded by the JSON body limit; the cap is checked below so that it answers 413, not 400.
  const textBody = z.object({
    kind: z.literal("text"),
    ciphertext: deps.b64(Number.MAX_SAFE_INTEGER),
    expiresIn: expiresIn(z.number()),
    oneTime: z.boolean().default(true),
  });
  const fileQuery = z.object({
    expiresIn: expiresIn(z.coerce.number()),
    oneTime: z
      .enum(["1", "0", "true", "false"])
      .optional()
      .transform((v) => v === undefined || v === "1" || v === "true"),
  });

  /** Drops expired ciphertext and purges rows past their keep, at most every 10 minutes per instance. */
  const sweep = async (request: FastifyRequest) => {
    if (Date.now() - lastSweep < SWEEP_EVERY_MS) return;
    lastSweep = Date.now();
    try {
      await pool.query("UPDATE shares SET ciphertext = NULL WHERE ciphertext IS NOT NULL AND expires_at <= now()");
      await pool.query("DELETE FROM shares WHERE expires_at < now() - make_interval(days => $1)", [KEEP_DAYS]);
    } catch (failure) {
      request.log.warn({ error: failure }, "share sweep failed");
    }
  };

  const checkSealed = (sealed: Buffer, maxPlaintext: number) => {
    if (sealed.length > maxPlaintext + AEAD_OVERHEAD) throw error(413, "too_large", `Shares of this kind can be at most ${maxPlaintext} bytes`);
    if (sealed.length < AEAD_OVERHEAD || sealed[0] !== AEAD_VERSION) throw error(400, "invalid", "ciphertext: not an AEAD envelope");
  };

  const create = async (request: FastifyRequest, kind: "text" | "file", sealed: Buffer, expiresIn: number, oneTime: boolean) => {
    checkSealed(sealed, kind === "text" ? limits.shareTextBytes : limits.shareFileBytes);
    await sweep(request);
    const { uid } = request.caller;
    return tx(pool, async (db) => {
      // One quota check at a time per user, so parallel uploads can't both slip under it.
      await db.query("SELECT 1 FROM users WHERE uid = $1 FOR NO KEY UPDATE", [uid]);
      const { rows } = await db.query<{ n: number; bytes: number }>(
        "SELECT count(*)::int AS n, COALESCE(sum(size), 0)::bigint AS bytes FROM shares WHERE owner_uid = $1 AND ciphertext IS NOT NULL AND expires_at > now()",
        [uid],
      );
      const live = rows[0]!;
      if (live.n >= limits.shareLinksPerUser) throw error(403, "quota_exceeded", `At most ${limits.shareLinksPerUser} share links at a time`);
      if (live.bytes + sealed.length > limits.shareBytesPerUser) throw error(403, "quota_exceeded", "Your share links hold too much; wait for some to expire");
      const id = randomBytes(16).toString("base64url");
      const inserted = await db.query<{ expires_at: Date }>(
        `INSERT INTO shares (id, owner_uid, kind, ciphertext, size, one_time, expires_at)
         VALUES ($1, $2, $3, $4, $5, $6, now() + make_interval(secs => $7::bigint / 1000.0)) RETURNING expires_at`,
        [id, uid, kind, sealed, sealed.length, oneTime, expiresIn],
      );
      return { id, expiresAt: inserted.rows[0]!.expires_at.getTime() };
    });
  };

  app.post("/v1/shares", async (request, reply) => {
    const body = textBody.parse(request.body);
    return reply.status(201).send(await create(request, "text", body.ciphertext, body.expiresIn, body.oneTime));
  });

  // The raw sealed bytes, not base64 in JSON: a third smaller, and no JSON parse of 10 MiB. The
  // octet-stream parser and the larger body limit only exist inside this scope.
  app.register(async (scope) => {
    const bodyLimit = limits.shareFileBytes + AEAD_OVERHEAD;
    scope.addContentTypeParser("application/octet-stream", { parseAs: "buffer", bodyLimit }, (_request, body, done) => done(null, body));
    scope.post("/v1/shares/file", { bodyLimit }, async (request, reply) => {
      const query = fileQuery.parse(request.query);
      const sealed = Buffer.isBuffer(request.body) ? request.body : Buffer.alloc(0);
      return reply.status(201).send(await create(request, "file", sealed, query.expiresIn, query.oneTime));
    });
  });

  // No HEAD route: running the handler for a HEAD would use up a one-time share and discard it.
  app.get<{ Params: { id: string } }>("/v1/shares/:id", { exposeHeadRoute: false }, async (request, reply) => {
    reply.header("cache-control", "no-store");
    const wait = opens.take(request.ip);
    if (wait > 0) throw error(429, "rate_limited", "Too many requests", { retryAfter: wait });
    const id = request.params.id;
    if (!SHARE_ID.test(id)) throw notFound();
    await sweep(request);
    // Locked, so two opens of a one-time share can't both read it before it is cleared.
    const share = await tx(pool, async (db) => {
      const { rows } = await db.query<ShareRow>(
        "SELECT kind, ciphertext, one_time, expires_at, opened_at, expires_at <= now() AS expired FROM shares WHERE id = $1 FOR UPDATE",
        [id],
      );
      const row = rows[0];
      if (!row) throw notFound();
      if (row.opened_at) throw error(410, "opened", "This link was already opened");
      if (row.expired || !row.ciphertext) throw error(410, "expired", "This link expired");
      if (row.one_time) await db.query("UPDATE shares SET opened_at = now(), ciphertext = NULL WHERE id = $1", [id]);
      return row;
    });
    return reply
      .headers({
        "x-share-kind": share.kind,
        "x-share-one-time": share.one_time ? "1" : "0",
        "x-share-expires-at": String(share.expires_at.getTime()),
      })
      .type("application/octet-stream")
      .send(share.ciphertext);
  });

  registerPage(app);
}
