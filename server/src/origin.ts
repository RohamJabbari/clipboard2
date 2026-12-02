// Sign in with Origin (docs/features/origin-identity.md, PROTOCOL.md → Sign in with Origin).
// Origin Identity says who someone is; the account key still only reaches a device that an existing
// device approved (or that created the account). Origin never sees a key, so a compromised Origin
// can at most ask the account's devices to let a new device in.
import { createHash } from "node:crypto";
import type { FastifyInstance, FastifyRequest } from "fastify";
import { z } from "zod";
import type pg from "pg";
import type { Db } from "./db.js";
import { tx } from "./db.js";
import { isP256Point, wrapTo } from "./keys.js";
import type { Identity } from "../vendor/origin-identity.js";
import { INDEFINITE_YEARS, SESSION_COLUMNS, sessionJson, type PasswordlessContext, type PasswordlessHelpers } from "./passwordless.js";

type Queryable = Pick<pg.PoolClient, "query">;

/** An Origin account, as introspection of a Clipboard2 access token tells it. */
export interface OriginUser {
  /** Origin's account id: stable across username changes. */
  sub: string;
  username: string;
  /** Only once verified at Origin. */
  email: string | null;
  /** The Clipboard2 uid an operator linked to this Origin account (`link-user`), if any. */
  appUserId: string | null;
}

export interface OriginVerifier {
  /** The person behind an access token issued to Clipboard2; null for anything else. Throws when Origin can't be reached. */
  verify(accessToken: string): Promise<OriginUser | null>;
}

/**
 * Checks tokens by introspection with the client secret (never by trusting the client). Only a
 * signed-in person's access token with write scope counts: API keys and read-only tokens can't
 * open a session that can read and change everything.
 */
export function originVerifier(identity: { introspect(token: string): Promise<Identity | null> }): OriginVerifier {
  return {
    async verify(accessToken) {
      const who = await identity.introspect(accessToken);
      if (!who || who.apiKey !== null || !who.canWrite || !Number.isSafeInteger(who.userId)) return null;
      return { sub: String(who.userId), username: who.username, email: who.email, appUserId: who.appUserId };
    },
  };
}

/** The token as sent: Origin's tokens are 43 base64url characters; anything far off isn't one. */
export const originToken = z.string().min(32).max(128);

type ErrorFactory = (status: number, code: string, message: string, extra?: Record<string, unknown>) => Error;

/** Verifies a token for a route: 403 when Origin sign-in is off here, 401 when the token isn't good, 503 when Origin is down. */
export async function checkOrigin(verifier: OriginVerifier | undefined, token: string, err: ErrorFactory): Promise<OriginUser> {
  if (!verifier) throw err(403, "feature_disabled", "Sign in with Origin isn't available on this server");
  let who: OriginUser | null;
  try {
    who = await verifier.verify(token);
  } catch {
    throw err(503, "unavailable", "Can't reach Origin right now; try again");
  }
  if (!who) throw err(401, "invalid_token", "That Origin sign-in isn't valid; sign in again");
  return who;
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

export interface OriginContext {
  pool: Db;
  origin?: OriginVerifier;
  error: ErrorFactory;
  throttleAuth: (request: FastifyRequest, subject: string) => Promise<void>;
  startSession: PasswordlessContext["startSession"];
  geoOf: PasswordlessContext["geoOf"];
  accountJson: (row: never) => unknown;
  /** The device-request helpers of the passwordless routes, so both kinds of sign-in check the same. */
  passwordless: PasswordlessHelpers;
}

/** The session token for a device that says it holds the account key, sealed to the account's identity key. */
export const sealedSessionInfo = (sessionId: string) => `c2/origin-session/v1/${sessionId}`;
export const sealedSessionAAD = (uid: string, sessionId: string) => `c2/origin-session/v1/${uid}/${sessionId}`;

/**
 * The Clipboard2 account of an Origin account: the one linked before, else the one an operator
 * linked (`app_user_id`), which is then remembered. A link to an account already tied to another
 * Origin account is refused rather than moved.
 */
export async function findOriginAccount(db: Queryable, who: OriginUser, err: ErrorFactory): Promise<string | null> {
  const { rows } = await db.query<{ uid: string }>("SELECT uid FROM users WHERE identity_sub = $1", [who.sub]);
  if (rows[0]) return rows[0].uid;
  if (!who.appUserId || !UUID.test(who.appUserId)) return null;
  const linked = await db.query<{ uid: string }>("UPDATE users SET identity_sub = $2 WHERE uid = $1 AND identity_sub IS NULL RETURNING uid", [
    who.appUserId,
    who.sub,
  ]);
  if (linked.rows[0]) return linked.rows[0].uid;
  const other = await db.query("SELECT 1 FROM users WHERE uid = $1", [who.appUserId]);
  if (other.rowCount) throw err(409, "origin_conflict", "That Clipboard2 account is linked to another Origin account");
  return null;
}

export function registerOrigin(app: FastifyInstance, ctx: OriginContext) {
  const { pool, passwordless } = ctx;
  const err = ctx.error;
  const signInBody = passwordless.windowed({ accessToken: originToken, holdsAccountKey: z.boolean().optional() });
  const linkBody = z.object({
    accessToken: originToken,
    /** Needed from a password session, which becomes this device's passwordless session. */
    devicePublicKey: z.string().regex(/^[A-Za-z0-9+/]{86}[A-Za-z0-9+/=]{2}$/, "base64").transform((v) => Buffer.from(v, "base64")).refine(isP256Point, "a P-256 point").optional(),
    platform: z.string().trim().max(20).optional(),
  });
  const tokenSubject = (token: string) => `origin:${createHash("sha256").update(token, "utf8").digest("hex")}`;
  const isUniqueViolation = (error: { code?: string }) => error.code === "23505";

  /**
   * A device signing in with Origin. The answer depends on what the server knows:
   * - `signed_in` (with `holdsAccountKey`): a device that kept the account key (a signed-in device, or
   *   one whose session ended) gets a new device session whose token is sealed to the account's
   *   identity key: only a device that can open the identity key, which takes the account key, can
   *   use it. No approval is needed for what the device already has.
   * - `pending`: a known account and a new device; the account's devices approve it with number
   *   matching and wrap the account key to it (poll `/v1/auth/device-requests/:id/poll`).
   * - `no_account`: no Clipboard2 account belongs to this Origin account yet; create one with
   *   `/v1/auth/passwordless/signup` and `originAccessToken`.
   */
  app.post("/v1/auth/origin", async (request, reply) => {
    const body = signInBody.parse(request.body);
    await ctx.throttleAuth(request, tokenSubject(body.accessToken));
    const who = await checkOrigin(ctx.origin, body.accessToken, err);
    const uid = await tx(pool, (db) => findOriginAccount(db, who, err)).catch((error: { code?: string }) => {
      if (isUniqueViolation(error)) throw err(409, "origin_conflict", "That Origin account is linked to another Clipboard2 account");
      throw error;
    });
    if (!uid) return { status: "no_account", username: who.username };

    const pub = body.device.publicKey;
    if (!body.holdsAccountKey) {
      const ticket = await passwordless.createDeviceRequest(request, uid, body.device, body.windowMs);
      return reply.status(201).send({ status: "pending", ...ticket });
    }
    // The same limits, pauses and blocks as a request, then a session only the account key can open.
    await passwordless.guardDeviceRequest(request, uid, pub);
    return tx(pool, async (db) => {
      const session = await ctx.startSession(db, uid, body.device.name, {
        kind: "device",
        platform: body.device.platform ?? null,
        devicePublicKey: pub,
        windowMs: body.windowMs,
        geo: ctx.geoOf(request),
      });
      const user = (await db.query("SELECT * FROM users WHERE uid = $1", [uid])).rows[0] as { public_key: Buffer };
      const sealed = wrapTo(user.public_key, Buffer.from(session.token, "utf8"), sealedSessionInfo(session.sessionId), sealedSessionAAD(uid, session.sessionId));
      return { status: "signed_in", sessionId: session.sessionId, sealedToken: sealed.toString("base64"), expiresAt: session.expiresAt, account: ctx.accountJson(user as never) };
    });
  });

  /**
   * Links the signed-in account to an Origin account: how every account moves to Origin. A device
   * session just links. A password session (a device that signed in with the password before Origin)
   * already holds the account key, so the session itself is the proof: it becomes this device's
   * passwordless session (indefinitely, as switching always did) and the password is retired for
   * good. The account's other password devices keep their sessions and move the same way.
   */
  app.post("/v1/account/origin", async (request) => {
    const body = linkBody.parse(request.body);
    const { uid, sessionKind, sessionId } = request.caller;
    await ctx.throttleAuth(request, `uid:${uid}`);
    if (sessionKind !== "device" && !body.devicePublicKey) throw err(400, "invalid", "devicePublicKey: required to move a password session");
    const who = await checkOrigin(ctx.origin, body.accessToken, err);
    if (who.appUserId && who.appUserId !== uid) throw err(409, "origin_conflict", "That Origin account belongs to another Clipboard2 account");
    return tx(pool, async (db) => {
      const { rows } = await db.query("UPDATE users SET identity_sub = $2 WHERE uid = $1 AND (identity_sub IS NULL OR identity_sub = $2) RETURNING uid", [uid, who.sub]);
      if (!rows[0]) throw err(409, "origin_conflict", "This account is linked to another Origin account; unlink it first");
      if (sessionKind !== "device") {
        await db.query(
          `UPDATE sessions SET kind = 'device', device_public_key = $2, platform = COALESCE($3, platform), window_ms = NULL,
             expires_at = now() + make_interval(years => $4) WHERE id = $1`,
          [sessionId, body.devicePublicKey, body.platform ?? null, INDEFINITE_YEARS],
        );
        await db.query(
          "UPDATE users SET auth_salt = NULL, auth_hash = NULL, kdf_salt = NULL, kdf_iterations = NULL, wrapped_account_key = NULL WHERE uid = $1",
          [uid],
        );
      }
      const user = (await db.query("SELECT * FROM users WHERE uid = $1", [uid])).rows[0] as never;
      const session = (await db.query(`SELECT ${SESSION_COLUMNS} FROM sessions WHERE id = $1`, [sessionId])).rows[0];
      return { account: ctx.accountJson(user), session: sessionJson({ ...session, current: true }) };
    }).catch((error: { code?: string }) => {
      if (isUniqueViolation(error)) throw err(409, "origin_conflict", "That Origin account is linked to another Clipboard2 account");
      throw error;
    });
  });

  /** Unlinks. Signing in with Origin then finds the account only through an operator's link, if any. */
  app.delete("/v1/account/origin", async (request, reply) => {
    await pool.query("UPDATE users SET identity_sub = NULL WHERE uid = $1", [request.caller.uid]);
    return reply.status(204).send();
  });
}
