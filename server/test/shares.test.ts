// Share links (docs/features/sharing.md → Share links): the API on real Postgres (embedded), the
// page's routes, and the page's own crypto module against docs/sync/test-vectors.json.
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { randomBytes, randomUUID } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import EmbeddedPostgres from "embedded-postgres";
import pg from "pg";
import type { FastifyInstance } from "fastify";
import { buildApp } from "../src/app.js";
import { limits as defaultLimits, type Limits } from "../src/config.js";
import { migrate } from "../src/db.js";
import type { BlobStorage } from "../src/services.js";
import { issueSignupCode } from "../src/auth.js";
import { serverKeys } from "../src/keys.js";
import type { ChangeFeed } from "../src/changes.js";
import * as cc from "../src/clientCrypto.js";
// The page's module, run as is: Node 24 has atob and crypto.subtle like a browser.
import * as page from "../public/share-crypto.js";

let embedded: EmbeddedPostgres;
let dataDir: string;
let pool: pg.Pool;
let app: FastifyInstance;
const keys = serverKeys(Buffer.alloc(32, 5));
const vectors = JSON.parse(readFileSync(new URL("../../docs/sync/test-vectors.json", import.meta.url), "utf8")).share;

const storage: BlobStorage = {
  signedPutUrl: async (path) => ({ url: `https://storage.test/${path}`, headers: {}, expiresAt: 0 }),
  signedGetUrl: async (path) => ({ url: `https://storage.test/${path}`, expiresAt: 0 }),
  delete: async () => {},
};

let published = 0;
const changes: ChangeFeed = { publish: () => void published++, next: async () => {}, close: async () => {} };

function rebuild(overrides: Partial<Limits> = {}, log?: string[]) {
  app = buildApp({
    pool,
    storage,
    keys,
    changes,
    limits: { ...defaultLimits(), ...overrides },
    ...(log ? { logger: true, logStream: { write: (line: string) => void log.push(line) } } : {}),
  });
}

beforeAll(async () => {
  dataDir = mkdtempSync(join(tmpdir(), "c2-sh-"));
  const port = 17432 + Math.floor(Math.random() * 1000);
  embedded = new EmbeddedPostgres({ databaseDir: dataDir, user: "postgres", password: "postgres", port, persistent: false, onLog: () => {} });
  await embedded.initialise();
  await embedded.start();
  await embedded.createDatabase("c2sh");
  pool = new pg.Pool({ connectionString: `postgres://postgres:postgres@localhost:${port}/c2sh`, max: 4 });
  await migrate(pool);
}, 120_000);

afterAll(async () => {
  await app?.close();
  await pool?.end();
  await embedded?.stop();
  rmSync(dataDir, { recursive: true, force: true });
});

beforeEach(async () => {
  await pool.query("TRUNCATE users, sessions, spaces, signup_codes, auth_attempts, shares CASCADE");
  published = 0;
  rebuild();
});

// MARK: Helpers

const b64 = (b: Buffer) => b.toString("base64");
const ITERATIONS = 100_000;
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;

interface User {
  uid: string;
  token: string;
  authKey: Buffer;
}

async function signUp(name: string): Promise<User> {
  const uid = randomUUID();
  const salt = randomBytes(16);
  const pk = cc.passwordKeys("pw-" + name, salt, ITERATIONS);
  const ak = randomBytes(32);
  const id = cc.keyPair();
  const personalSpaceId = randomUUID();
  const res = await app.inject({
    method: "POST",
    url: "/v1/auth/signup",
    headers: { "x-forwarded-for": "10.0.0.1" },
    payload: {
      email: `${name}-${uid.slice(0, 6)}@example.com`,
      authKey: b64(pk.authKey),
      kdf: { salt: b64(salt), iterations: ITERATIONS },
      uid,
      wrappedAccountKey: b64(cc.aeadSeal(pk.wrapKey, ak, cc.aad.accountKey(uid))),
      publicKey: b64(id.pub),
      wrappedPrivateKey: b64(cc.aeadSeal(ak, id.priv, cc.aad.privateKey(uid))),
      personalSpace: { id: personalSpaceId, wrappedKey: b64(cc.wrapSpaceKey(randomBytes(32), personalSpaceId, uid, id.pub)) },
      deviceName: "test",
      signupCode: (await issueSignupCode(pool, null)).code,
    },
  });
  expect(res.statusCode).toBe(201);
  return { uid, token: res.json().token, authKey: pk.authKey };
}

const auth = (user: User | null) => (user ? { authorization: `Bearer ${user.token}` } : {});

function shareText(user: User | null, sealed: Buffer, options: { expiresIn?: number; oneTime?: boolean } = {}) {
  return app.inject({
    method: "POST",
    url: "/v1/shares",
    headers: { ...auth(user), "x-forwarded-for": "10.0.0.1" },
    payload: { kind: "text", ciphertext: b64(sealed), ...options },
  });
}

function shareFile(user: User | null, sealed: Buffer, query = "") {
  return app.inject({
    method: "POST",
    url: "/v1/shares/file" + query,
    headers: { ...auth(user), "x-forwarded-for": "10.0.0.1", "content-type": "application/octet-stream" },
    payload: sealed,
  });
}

const openShare = (id: string, ip = "10.9.9.9") => app.inject({ method: "GET", url: `/v1/shares/${id}`, headers: { "x-forwarded-for": ip } });

const sealText = (key: Buffer, header: object) => cc.aeadSeal(key, Buffer.from(JSON.stringify(header)), "c2/share/v1/text");
/** A valid envelope of the given total size (the server can't tell it from a real one). */
const envelope = (size: number) => Buffer.concat([Buffer.from([1]), randomBytes(size - 1)]);
const shareRow = async (id: string) => (await pool.query("SELECT * FROM shares WHERE id = $1", [id])).rows[0];

// MARK: API

describe("share links", () => {
  it("creates a text share and serves its exact bytes to anyone with the id", async () => {
    const alice = await signUp("alice");
    const sealed = sealText(randomBytes(32), { v: 1, type: "text", text: "hi" });
    const before = Date.now();
    published = 0; // sign-up woke the feed; shares never do
    const created = await shareText(alice, sealed, { oneTime: false });
    expect(created.statusCode).toBe(201);
    const { id, expiresAt } = created.json();
    expect(id).toMatch(/^[A-Za-z0-9_-]{22}$/);
    expect(expiresAt).toBeGreaterThanOrEqual(before + 24 * HOUR - 1000);
    expect(expiresAt).toBeLessThanOrEqual(Date.now() + 24 * HOUR + 1000);
    expect(published).toBe(0);

    const opened = await openShare(id);
    expect(opened.statusCode).toBe(200);
    expect(opened.rawPayload.equals(sealed)).toBe(true);
    expect(opened.headers["content-type"]).toBe("application/octet-stream");
    expect(opened.headers["x-share-kind"]).toBe("text");
    expect(opened.headers["x-share-one-time"]).toBe("0");
    expect(opened.headers["x-share-expires-at"]).toBe(String(expiresAt));
    expect(opened.headers["cache-control"]).toBe("no-store");
    // Not one-time: it opens again.
    expect((await openShare(id)).rawPayload.equals(sealed)).toBe(true);
    expect((await shareRow(id)).opened_at).toBeNull();
  });

  it("opens a one-time share once and drops its ciphertext", async () => {
    const alice = await signUp("alice");
    const sealed = sealText(randomBytes(32), { v: 1, type: "secret", name: "n", value: "v" });
    const { id } = (await shareText(alice, sealed)).json();
    const first = await openShare(id);
    expect(first.statusCode).toBe(200);
    expect(first.headers["x-share-one-time"]).toBe("1");
    expect(first.rawPayload.equals(sealed)).toBe(true);
    const row = await shareRow(id);
    expect(row.ciphertext).toBeNull();
    expect(row.opened_at).not.toBeNull();
    const second = await openShare(id);
    expect(second.statusCode).toBe(410);
    expect(second.json().error).toBe("opened");
    expect(second.headers["cache-control"]).toBe("no-store");
  });

  it("gives a one-time share to only one of two concurrent opens", async () => {
    const alice = await signUp("alice");
    const { id } = (await shareText(alice, envelope(100))).json();
    const results = await Promise.all([openShare(id), openShare(id), openShare(id)]);
    expect(results.map((r) => r.statusCode).sort()).toEqual([200, 410, 410]);
  });

  it("answers 410 expired past the expiry", async () => {
    const alice = await signUp("alice");
    const { id } = (await shareText(alice, envelope(100), { expiresIn: MINUTE, oneTime: false })).json();
    expect((await openShare(id)).statusCode).toBe(200);
    await pool.query("UPDATE shares SET expires_at = now() - interval '1 second' WHERE id = $1", [id]);
    const res = await openShare(id);
    expect(res.statusCode).toBe(410);
    expect(res.json().error).toBe("expired");
  });

  it("checks expiresIn and the envelope", async () => {
    const alice = await signUp("alice");
    for (const expiresIn of [MINUTE - 1, 7 * 24 * HOUR + 1, 1.5 * MINUTE + 0.5]) {
      const res = await shareText(alice, envelope(100), { expiresIn });
      expect(res.statusCode).toBe(400);
      expect(res.json().error).toBe("invalid");
    }
    expect((await shareText(alice, envelope(100), { expiresIn: 7 * 24 * HOUR })).statusCode).toBe(201);
    expect((await shareText(alice, envelope(100), { expiresIn: MINUTE })).statusCode).toBe(201);
    expect((await shareFile(alice, envelope(100), "?expiresIn=59999")).statusCode).toBe(400);
    expect((await shareFile(alice, envelope(100), "?expiresIn=soon")).statusCode).toBe(400);
    // Too short, or not version 1.
    expect((await shareText(alice, envelope(28))).statusCode).toBe(400);
    expect((await shareText(alice, Buffer.concat([Buffer.from([2]), randomBytes(40)]))).statusCode).toBe(400);
    expect((await shareFile(alice, Buffer.alloc(0))).statusCode).toBe(400);
    expect((await shareFile(alice, Buffer.concat([Buffer.from([2]), randomBytes(40)]))).statusCode).toBe(400);
  });

  it("caps text at 64 KiB and files at 10 MiB, plus the AEAD overhead", async () => {
    const alice = await signUp("alice");
    expect((await shareText(alice, envelope(64 * 1024 + 29))).statusCode).toBe(201);
    const text = await shareText(alice, envelope(64 * 1024 + 30));
    expect(text.statusCode).toBe(413);
    expect(text.json().error).toBe("too_large");
    const file = await shareFile(alice, envelope(10 * 1024 * 1024 + 30));
    expect(file.statusCode).toBe(413);
    expect(file.json().error).toBe("too_large");
  });

  it("round-trips a file share with its options", async () => {
    const alice = await signUp("alice");
    const sealed = envelope(10 * 1024 * 1024 + 29);
    published = 0;
    const created = await shareFile(alice, sealed, `?expiresIn=${HOUR}&oneTime=0`);
    expect(created.statusCode).toBe(201);
    const { id, expiresAt } = created.json();
    expect(Math.abs(expiresAt - Date.now() - HOUR)).toBeLessThan(5000);
    const opened = await openShare(id);
    expect(opened.statusCode).toBe(200);
    expect(opened.headers["x-share-kind"]).toBe("file");
    expect(opened.headers["x-share-one-time"]).toBe("0");
    expect(opened.rawPayload.equals(sealed)).toBe(true);
    // oneTime defaults to true.
    const once = (await shareFile(alice, envelope(64))).json();
    expect((await openShare(once.id)).headers["x-share-one-time"]).toBe("1");
    expect(published).toBe(0);
  });

  it("leaves JSON bodies elsewhere unchanged", async () => {
    const alice = await signUp("alice");
    const res = await app.inject({
      method: "PUT",
      url: "/v1/account/username",
      headers: { ...auth(alice), "content-type": "application/octet-stream" },
      payload: Buffer.from("x"),
    });
    expect(res.statusCode).toBe(415);
  });

  it("holds each user to their share quota", async () => {
    rebuild({ shareLinksPerUser: 2, shareBytesPerUser: 1000 });
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const first = (await shareText(alice, envelope(100))).json();
    expect((await shareText(alice, envelope(100))).statusCode).toBe(201);
    const over = await shareText(alice, envelope(100));
    expect(over.statusCode).toBe(403);
    expect(over.json().error).toBe("quota_exceeded");
    // Others aren't affected; an opened share no longer counts.
    expect((await shareText(bob, envelope(100))).statusCode).toBe(201);
    await openShare(first.id);
    expect((await shareText(alice, envelope(100))).statusCode).toBe(201);
    // Bytes: 900 + 100 fits, one more byte doesn't.
    expect((await shareFile(bob, envelope(900))).statusCode).toBe(201);
    await pool.query("UPDATE shares SET expires_at = now() - interval '1 second' WHERE owner_uid = $1 AND size = 100", [bob.uid]);
    expect((await shareFile(bob, envelope(101))).json().error).toBe("quota_exceeded");
    expect((await shareFile(bob, envelope(100))).statusCode).toBe(201);
  });

  it("limits opens per IP", async () => {
    rebuild({ shareOpensPerMinute: 2 });
    const alice = await signUp("alice");
    const { id } = (await shareText(alice, envelope(100), { oneTime: false })).json();
    expect((await openShare(id)).statusCode).toBe(200);
    expect((await openShare("nope")).statusCode).toBe(404);
    const limited = await openShare(id);
    expect(limited.statusCode).toBe(429);
    expect(limited.json().error).toBe("rate_limited");
    expect(Number(limited.headers["retry-after"])).toBeGreaterThan(0);
    expect((await openShare(id, "10.8.8.8")).statusCode).toBe(200);
  });

  it("needs a session to create, none to open", async () => {
    const alice = await signUp("alice");
    expect((await shareText(null, envelope(100))).statusCode).toBe(401);
    expect((await shareFile(null, envelope(100))).statusCode).toBe(401);
    const { id } = (await shareText(alice, envelope(100))).json();
    // HEAD would use up a one-time share, so it isn't a public route.
    expect((await app.inject({ method: "HEAD", url: `/v1/shares/${id}` })).statusCode).toBe(401);
    expect((await openShare(id)).statusCode).toBe(200);
  });

  it("answers 404 for malformed and unknown ids", async () => {
    for (const id of ["short", "A".repeat(23), "AAAAAAAAAAAAAAAAAAAA%2B%2B", randomBytes(16).toString("base64url")]) {
      const res = await openShare(id);
      expect(res.statusCode).toBe(404);
      expect(res.json().error).toBe("not_found");
    }
  });

  it("deletes a user's shares with their account", async () => {
    const alice = await signUp("alice");
    const { id } = (await shareText(alice, envelope(100))).json();
    const res = await app.inject({ method: "DELETE", url: "/v1/account", headers: auth(alice), payload: { authKey: b64(alice.authKey) } });
    expect(res.statusCode).toBe(204);
    expect(await shareRow(id)).toBeUndefined();
    expect((await openShare(id)).statusCode).toBe(404);
  });

  it("sweeps expired ciphertext and purges rows a week past expiry", async () => {
    const alice = await signUp("alice");
    const ids = [];
    for (let i = 0; i < 3; i++) ids.push((await shareText(alice, envelope(100), { oneTime: false })).json().id);
    await pool.query("UPDATE shares SET expires_at = now() - interval '1 hour' WHERE id = $1", [ids[0]]);
    await pool.query("UPDATE shares SET expires_at = now() - interval '8 days' WHERE id = $1", [ids[1]]);
    rebuild(); // a fresh instance sweeps on its first share request
    expect((await openShare(ids[2])).statusCode).toBe(200);
    expect((await shareRow(ids[0])).ciphertext).toBeNull();
    expect(await shareRow(ids[1])).toBeUndefined();
    expect((await shareRow(ids[2])).ciphertext).not.toBeNull();
    expect((await openShare(ids[0])).json().error).toBe("expired");
    expect((await openShare(ids[1])).statusCode).toBe(404);
  });

  it("never sees the key or the plaintext", async () => {
    const log: string[] = [];
    rebuild({}, log);
    const urls: string[] = [];
    app.addHook("onRequest", async (request) => void urls.push(request.url));
    const alice = await signUp("alice");
    const key = randomBytes(32);
    const plaintext = Buffer.from(vectors.items[1].plaintext, "base64");
    const sealed = cc.aeadSeal(key, plaintext, "c2/share/v1/text");
    const { id } = (await shareText(alice, sealed)).json();
    const link = `https://example.test/s/${id}#k=${key.toString("base64url")}&o=1`;
    // What the page does: fetch by id, then open with the fragment's key.
    const opened = await openShare(id);
    const fragment = page.parseFragment(new URL(link).hash);
    expect(fragment?.oneTime).toBe(true);
    const { header } = await page.openShare(fragment!.key, new Uint8Array(opened.rawPayload), opened.headers["x-share-kind"]);
    expect(header.password).toBe("correct-horse");
    await openShare(id); // the 410 path logs too

    const rows = JSON.stringify((await pool.query("SELECT * FROM shares")).rows.map((r) => ({ ...r, ciphertext: r.ciphertext?.toString("hex") })));
    const seen = [rows, log.join("\n"), urls.join("\n")];
    expect(log.join("")).toContain(`/v1/shares/${id}`);
    expect(urls).toContain(`/v1/shares/${id}`);
    const secrets = [key.toString("base64"), key.toString("base64url"), key.toString("hex"), plaintext.toString("utf8"), plaintext.toString("hex"), "correct-horse"];
    for (const haystack of seen) for (const secret of secrets) expect(haystack).not.toContain(secret);
  });
});

// MARK: The page

describe("share page", () => {
  const CSP =
    "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self' blob: data:; font-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";

  const expectPageHeaders = (headers: Record<string, unknown>) => {
    expect(headers["content-security-policy"]).toBe(CSP);
    expect(headers["referrer-policy"]).toBe("no-referrer");
    expect(headers["cache-control"]).toBe("no-store");
    expect(headers["x-content-type-options"]).toBe("nosniff");
    expect(headers["x-robots-tag"]).toBe("noindex");
  };

  it("serves the page at /s/<id> with only relative URLs", async () => {
    const res = await app.inject({ method: "GET", url: "/s/x" });
    expect(res.statusCode).toBe(200);
    expect(res.headers["content-type"]).toBe("text/html; charset=utf-8");
    expectPageHeaders(res.headers);
    const html = res.body;
    expect(html).toContain("<title>Shared with Clipboard2</title>");
    expect(html).toContain('<meta name="robots" content="noindex" />');
    expect(html).toContain('<meta name="referrer" content="no-referrer" />');
    // No inline script or style (the CSP would block them), and nothing absolute or external.
    expect(html).not.toMatch(/<script(?![^>]*\ssrc=)[^>]*>/);
    expect(html).not.toMatch(/<style|\sstyle=|\son[a-z]+=/i);
    const urls = [...html.matchAll(/\s(?:src|href)="([^"]*)"/g)].map((m) => m[1]!);
    expect(urls.sort()).toEqual(["data:,", "share.css", "share.js"]);
  });

  it("serves the assets with their types, ahead of /s/:id", async () => {
    for (const [name, type] of [
      ["share.css", "text/css; charset=utf-8"],
      ["share.js", "text/javascript; charset=utf-8"],
      ["share-crypto.js", "text/javascript; charset=utf-8"],
    ] as const) {
      const res = await app.inject({ method: "GET", url: `/s/${name}` });
      expect(res.statusCode).toBe(200);
      expect(res.headers["content-type"]).toBe(type);
      expectPageHeaders(res.headers);
      expect(res.body).toBe(readFileSync(new URL(`../public/${name}`, import.meta.url), "utf8"));
    }
  });

  it("serves its fonts itself, for the page only", async () => {
    for (const weight of [600, 700]) {
      const res = await app.inject({ method: "GET", url: `/s/fonts/barlow-${weight}.woff2` });
      expect(res.statusCode).toBe(200);
      expect(res.headers["content-type"]).toBe("font/woff2");
      expectPageHeaders(res.headers);
      expect(res.rawPayload.subarray(0, 4).toString()).toBe("wOF2");
    }
  });

  it("keeps the scripts relative and the decrypted data out of innerHTML", () => {
    const script = readFileSync(new URL("../public/share.js", import.meta.url), "utf8");
    expect(script).toContain('"../v1/shares/"');
    expect(script).not.toMatch(/innerHTML|outerHTML|insertAdjacentHTML|document\.write|https?:\/\//);
    const crypto = readFileSync(new URL("../public/share-crypto.js", import.meta.url), "utf8");
    expect(crypto).not.toMatch(/fetch\(|https?:\/\//);
  });
});

// MARK: The page's crypto

describe("share-crypto.js", () => {
  const unb64 = (s: string) => new Uint8Array(Buffer.from(s, "base64"));
  const key = unb64(vectors.key);

  it("opens every vector", async () => {
    for (const item of vectors.items) {
      expect(item.aad).toBe("c2/share/v1/" + item.kind);
      const plaintext = await page.openSealed(key, unb64(item.sealed), item.kind);
      expect(Buffer.from(plaintext).toString("base64")).toBe(Buffer.from(unb64(item.plaintext)).toString("base64"));
      const opened = await page.openShare(key, unb64(item.sealed), item.kind);
      expect(opened.header).toEqual(JSON.parse(item.header));
      if (item.kind === "file") expect(Buffer.from(opened.file!).toString("base64")).toBe(item.file);
      else expect(opened.file).toBeNull();
    }
  });

  it("rejects the wrong kind, key or a damaged envelope", async () => {
    const item = vectors.items[0];
    const sealed = unb64(item.sealed);
    await expect(page.openShare(key, sealed, "file")).rejects.toThrow();
    await expect(page.openShare(new Uint8Array(32), sealed, "text")).rejects.toThrow();
    const flipped = sealed.slice();
    flipped[flipped.length - 1]! ^= 1;
    await expect(page.openShare(key, flipped, "text")).rejects.toThrow();
    await expect(page.openShare(key, sealed.subarray(0, 28), "text")).rejects.toThrow();
  });

  it("parses the link's fragment back to the key and the one-time flag", () => {
    const url = new URL(vectors.link.url);
    expect(url.pathname).toBe(new URL(vectors.link.base).pathname + "/s/" + vectors.link.id);
    const fragment = page.parseFragment(url.hash);
    expect(Buffer.from(fragment!.key).toString("base64")).toBe(vectors.key);
    expect(fragment!.oneTime).toBe(vectors.link.oneTime);
    expect(page.parseFragment("#k=" + vectors.keyBase64url)?.oneTime).toBe(false);
    for (const hash of ["", "#", "#o=1", "#k=abc", "#k=" + vectors.keyBase64url + "A", "#k=" + vectors.key]) expect(page.parseFragment(hash)).toBeNull();
  });

  it("splits a file plaintext at the first zero byte", () => {
    const { header, bytes } = page.splitFile(new Uint8Array([123, 125, 0, 1, 0, 2]));
    expect([...header]).toEqual([123, 125]);
    expect([...bytes]).toEqual([1, 0, 2]);
    expect(() => page.splitFile(new Uint8Array([123, 125]))).toThrow();
  });
});
