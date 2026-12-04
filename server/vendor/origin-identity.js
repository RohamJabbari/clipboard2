// Vendored from the origin repository, packages/identity-node (@origin/identity, zero dependencies), branch main,
// commit d56d0fa. The server's Docker build only sees this repository, so the file is copied rather than installed.
// Update it by copying index.js again; do not edit it here.
// @ts-check
// Origin Identity for Node servers (Node 20+, no dependencies).
//
// Server side: check bearer tokens and API keys by introspection, cached for
// 30 s, with middleware for Express or Connect, Fastify, and plain node:http.
// Client side: the OAuth 2.1 helpers a Node app needs when it signs people in
// itself (PKCE, code exchange, refresh, revoke, device flow).
//
//   import { OriginIdentity } from "@origin/identity";
//   const identity = new OriginIdentity({ clientId: "raha", clientSecret: process.env.IDENTITY_CLIENT_SECRET });
//   app.use("/api", identity.middleware());          // req.identity = { userId, username, canWrite, apiKey }

import { createHash, randomBytes } from "node:crypto";

const DEVICE_GRANT = "urn:ietf:params:oauth:grant-type:device_code";
/** Identity's public address, on its own origin. */
export const PUBLIC_IDENTITY_URL = "https://id.originkit.net/identity";
const CACHE_PRUNE_AT = 1024;

/**
 * @typedef {object} Identity
 * @property {number} userId
 * @property {string} username
 * @property {string | null} displayName
 * @property {boolean} canWrite
 * @property {string | null} apiKey  Name of the API key in use, or null for a signed-in person.
 * @property {string | null} email  Only once the person verified it; null otherwise.
 * @property {string | null} appUserId  This app's own user id for the account, when an admin linked one.
 * @property {string} appSub  The account id this app knows the person by: `String(userId)`, unless another
 *   account of theirs was merged into this one and its account here is the one that stays. Key app data on
 *   this, never on `userId`.
 * @property {string[]} mergedFrom  Accounts merged into this one (closed); their ids may be in the app's records.
 */

/**
 * @typedef {object} Tokens
 * @property {string} access_token
 * @property {string} refresh_token  Single use: store the new one after every refresh.
 * @property {number} expires_in
 * @property {string} scope
 * @property {"Bearer"} token_type
 */

/**
 * @typedef {object} DeviceAuthorization
 * @property {string} device_code
 * @property {string} user_code  Show it on screen.
 * @property {string} verification_uri
 * @property {string} verification_uri_complete  Show it as a QR code.
 * @property {number} expires_in
 * @property {number} interval
 * @property {number} match_number  Show it big: the person picks it on a signed-in device.
 */

/** An error from an identity OAuth endpoint, with its RFC 6749 code. */
export class IdentityError extends Error {
  /** @param {string} code @param {string} [description] @param {number} [status] */
  constructor(code, description, status) {
    super(description ? `${code}: ${description}` : code);
    this.code = code;
    this.status = status;
  }
}

/** @param {Buffer} bytes */
const base64url = (bytes) => bytes.toString("base64url");

/** A PKCE pair: send `challenge` (S256) to authorize, `verifier` to the token endpoint. */
export function pkce() {
  const verifier = base64url(randomBytes(32));
  const challenge = base64url(createHash("sha256").update(verifier).digest());
  return { verifier, challenge };
}

/**
 * A new id for one device, to send as `deviceId` with every sign-in from it
 * so My account groups its sessions. Make it once per device and keep it.
 */
export function newDeviceId() {
  return base64url(randomBytes(24));
}

/** The `device_id` form field, when there is one. @param {string | undefined} deviceId */
const deviceField = (deviceId) => (deviceId ? { device_id: deviceId } : {});

/** @param {string | undefined} header */
export function bearerOf(header) {
  return header?.startsWith("Bearer ") ? header.slice(7) : "";
}

const sleep = (/** @type {number} */ ms, /** @type {AbortSignal | undefined} */ signal) =>
  new Promise((resolve, reject) => {
    const timer = setTimeout(resolve, ms);
    signal?.addEventListener("abort", () => {
      clearTimeout(timer);
      reject(signal.reason);
    });
  });

export class OriginIdentity {
  /**
   * @param {object} options
   * @param {string} [options.url]  Where this server reaches identity: IDENTITY_URL, else
   *   http://127.0.0.1:7120 (on the server). From elsewhere, the public address.
   * @param {string} [options.publicUrl]  Where people's browsers reach identity, for authorizeUrl:
   *   IDENTITY_PUBLIC_URL, else PUBLIC_IDENTITY_URL.
   * @param {string} options.clientId  The app's id in identity's clients.json.
   * @param {string} [options.clientSecret]  The backend's secret; required for introspection.
   * @param {number} [options.cacheSeconds]
   * @param {typeof fetch} [options.fetch]
   */
  constructor({
    url = process.env.IDENTITY_URL ?? "http://127.0.0.1:7120",
    publicUrl = process.env.IDENTITY_PUBLIC_URL ?? PUBLIC_IDENTITY_URL,
    clientId,
    clientSecret,
    cacheSeconds = 30,
    fetch = globalThis.fetch,
  }) {
    this.url = url.replace(/\/+$/, "");
    this.publicUrl = publicUrl.replace(/\/+$/, "");
    this.clientId = clientId;
    this.clientSecret = clientSecret;
    this.ttl = cacheSeconds * 1000;
    this.fetch = fetch;
    /** @type {Map<string, { identity: Identity, at: number }>} */
    this.cache = new Map();
  }

  /**
   * POST a form to an OAuth endpoint and return the JSON reply.
   * @param {string} path @param {Record<string, string>} form @param {boolean} [withSecret]
   */
  async post(path, form, withSecret = false) {
    /** @type {Record<string, string>} */
    const headers = { "Content-Type": "application/x-www-form-urlencoded" };
    if (withSecret) {
      if (!this.clientSecret) throw new Error("clientSecret is required for this call");
      headers.Authorization = `Basic ${Buffer.from(`${this.clientId}:${this.clientSecret}`).toString("base64")}`;
    }
    const res = await this.fetch(`${this.url}/api/oauth/${path}`, {
      method: "POST",
      headers,
      body: new URLSearchParams({ client_id: this.clientId, ...form }),
    });
    const text = await res.text();
    const data = text ? JSON.parse(text) : {};
    if (!res.ok) throw new IdentityError(data.error ?? "server_error", data.error_description, res.status);
    return data;
  }

  // Server side: checking tokens.

  /**
   * Who a bearer token (access token or API key) belongs to, or null if it is
   * not valid for this app. Answers are cached.
   * @param {string} token
   * @returns {Promise<Identity | null>}
   */
  async introspect(token) {
    if (token.length < 32 || token.length > 128) return null;
    const key = createHash("sha256").update(token).digest("hex");
    const hit = this.cache.get(key);
    if (hit && Date.now() - hit.at < this.ttl) return hit.identity;

    const reply = await this.post("introspect", { token }, true);
    if (!reply.active) {
      this.cache.delete(key);
      return null;
    }
    /** @type {Identity} */
    const identity = {
      userId: Number(reply.sub),
      username: reply.username,
      displayName: reply.display_name ?? null,
      canWrite: String(reply.scope ?? "").split(" ").includes("write"),
      apiKey: reply.api_key ?? null,
      email: reply.email ?? null,
      appUserId: reply.app_user_id ?? null,
      appSub: reply.app_sub ?? String(reply.sub),
      mergedFrom: reply.merged_from ?? [],
    };
    if (this.cache.size >= CACHE_PRUNE_AT) {
      for (const [k, v] of this.cache) if (Date.now() - v.at >= this.ttl) this.cache.delete(k);
    }
    this.cache.set(key, { identity, at: Date.now() });
    return identity;
  }

  /** Drop a token from the cache, e.g. after the app answered 401. @param {string} token */
  forget(token) {
    this.cache.delete(createHash("sha256").update(token).digest("hex"));
  }

  /**
   * Check a request: GET and HEAD need read access, other methods write access.
   * @param {{ method?: string, headers: Record<string, string | string[] | undefined> }} req
   * @returns {Promise<{ status: 200, identity: Identity } | { status: 401 | 403 | 503, error: string }>}
   */
  async check(req) {
    const header = req.headers.authorization;
    let identity;
    try {
      identity = await this.introspect(bearerOf(Array.isArray(header) ? header[0] : header));
    } catch (e) {
      console.error(`origin-identity: introspection failed: ${e}`);
      return { status: 503, error: "the sign-in service is not responding" };
    }
    if (!identity) return { status: 401, error: "not signed in" };
    const readOnly = req.method === "GET" || req.method === "HEAD";
    if (!readOnly && !identity.canWrite) return { status: 403, error: "this token is read-only" };
    return { status: 200, identity };
  }

  /** Express or Connect middleware. Sets `req.identity`. */
  middleware() {
    /** @param {any} req @param {any} res @param {(err?: unknown) => void} next */
    return async (req, res, next) => {
      const result = await this.check(req);
      if (result.status !== 200) {
        res.statusCode = result.status;
        res.setHeader("Content-Type", "application/json");
        return res.end(JSON.stringify({ error: result.error }));
      }
      req.identity = result.identity;
      next();
    };
  }

  /** Fastify `onRequest` hook. Sets `request.identity`. */
  fastifyHook() {
    /** @param {any} request @param {any} reply */
    return async (request, reply) => {
      const result = await this.check(request);
      if (result.status !== 200) return reply.code(result.status).send({ error: result.error });
      request.identity = result.identity;
    };
  }

  /**
   * Wrap a plain node:http handler; it gets the identity as a third argument.
   * @param {(req: import("node:http").IncomingMessage, res: import("node:http").ServerResponse, identity: Identity) => unknown} handler
   */
  protect(handler) {
    /** @param {import("node:http").IncomingMessage} req @param {import("node:http").ServerResponse} res */
    return async (req, res) => {
      const result = await this.check(req);
      if (result.status !== 200) {
        res.writeHead(result.status, { "Content-Type": "application/json" });
        return res.end(JSON.stringify({ error: result.error }));
      }
      return handler(req, res, result.identity);
    };
  }

  // Client side: signing people in.

  /**
   * Where to send a person to sign in. Keep `verifier` and `state` until they come back.
   * `deviceId` (see `newDeviceId`) groups the sign-in with others from the same device.
   * @param {{ redirectUri: string, scope?: string, deviceName?: string, deviceId?: string, screen?: "signup" }} options
   */
  authorizeUrl({ redirectUri, scope, deviceName, deviceId, screen }) {
    const { verifier, challenge } = pkce();
    const state = base64url(randomBytes(16));
    const params = new URLSearchParams({
      response_type: "code",
      client_id: this.clientId,
      redirect_uri: redirectUri,
      code_challenge: challenge,
      code_challenge_method: "S256",
      state,
      ...(scope && { scope }),
      ...(deviceName && { device_name: deviceName }),
      ...deviceField(deviceId),
      ...(screen && { screen }),
    });
    return { url: `${this.publicUrl}/authorize?${params}`, verifier, state };
  }

  /**
   * Exchange the code from the return address for tokens.
   * @param {{ code: string, verifier: string, redirectUri: string, deviceId?: string }} options
   * @returns {Promise<Tokens>}
   */
  exchangeCode({ code, verifier, redirectUri, deviceId }) {
    return this.post("token", {
      grant_type: "authorization_code",
      code,
      code_verifier: verifier,
      redirect_uri: redirectUri,
      ...deviceField(deviceId),
    });
  }

  /**
   * New tokens for a refresh token. Store the new refresh token: the old one is spent,
   * and using it again ends the whole sign-in.
   * @param {string} refreshToken
   * @returns {Promise<Tokens>}
   */
  refresh(refreshToken) {
    return this.post("token", { grant_type: "refresh_token", refresh_token: refreshToken });
  }

  /** Sign out: revoke a refresh token (ends the sign-in) or an access token. @param {string} token */
  async revoke(token) {
    await this.post("revoke", { token });
  }

  /**
   * The signed-in person of an access token.
   * @param {string} accessToken
   */
  async userinfo(accessToken) {
    const res = await this.fetch(`${this.url}/api/oauth/userinfo`, { headers: { Authorization: `Bearer ${accessToken}` } });
    if (!res.ok) throw new IdentityError(res.status === 401 ? "invalid_token" : "server_error", "", res.status);
    return res.json();
  }

  /**
   * Start the device flow (TVs): show `user_code`, a QR code of
   * `verification_uri_complete` and `match_number`. With `loginHint` (the
   * username or email the person typed) their signed-in devices are asked;
   * without, signed-in devices on the same network are.
   * @param {{ scope?: string, deviceName?: string, loginHint?: string, deviceId?: string }} [options]
   * @returns {Promise<DeviceAuthorization>}
   */
  startDeviceFlow({ scope, deviceName, loginHint, deviceId } = {}) {
    return this.post("device", {
      ...(scope && { scope }),
      ...(deviceName && { device_name: deviceName }),
      ...(loginHint && { login_hint: loginHint }),
      ...deviceField(deviceId),
    });
  }

  /**
   * Poll until the person approves (tokens), denies (IdentityError access_denied)
   * or the code expires (expired_token). Honours `interval` and `slow_down`.
   * @param {DeviceAuthorization} device
   * @param {{ signal?: AbortSignal, deviceId?: string }} [options]
   * @returns {Promise<Tokens>}
   */
  async pollDeviceFlow(device, { signal, deviceId } = {}) {
    let interval = device.interval * 1000;
    for (;;) {
      await sleep(interval, signal);
      try {
        return await this.post("token", { grant_type: DEVICE_GRANT, device_code: device.device_code, ...deviceField(deviceId) });
      } catch (e) {
        if (!(e instanceof IdentityError)) throw e;
        if (e.code === "slow_down") interval += 5000;
        else if (e.code !== "authorization_pending") throw e;
      }
    }
  }
}
