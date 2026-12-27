// Integration tests: real Postgres (embedded), fake token verifier and blob storage.
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { randomUUID, randomBytes } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import EmbeddedPostgres from "embedded-postgres";
import pg from "pg";
import type { FastifyInstance } from "fastify";
import { postgresChanges } from "../src/changes.js";
import { buildApp } from "../src/app.js";
import { limits as defaultLimits, type Limits } from "../src/config.js";
import { migrate } from "../src/db.js";
import { cpSync, writeFileSync } from "node:fs";
import type { BlobStorage } from "../src/services.js";
import { issueSignupCode } from "../src/auth.js";
import { Semaphore } from "../src/rateLimit.js";
import * as cc from "../src/clientCrypto.js";
import { serverKeys } from "../src/keys.js";
import type { PushMessage, PushResult, PushSender } from "../src/apns.js";
import { vi } from "vitest";

let embedded: EmbeddedPostgres;
let dataDir: string;
let pool: pg.Pool;
let app: FastifyInstance;
let currentLimits: Limits;
const deletedPaths: string[] = [];
const testKeys = serverKeys(Buffer.alloc(32, 7));

const storage: BlobStorage = {
  async signedPutUrl(path, size, options = {}) {
    const headers: Record<string, string> = { "x-goog-content-length-range": `0,${size}` };
    if (options.ifGenerationMatch) headers["x-goog-if-generation-match"] = "0";
    return { url: `https://storage.test/${path}?put`, headers, expiresAt: Date.now() + 1000 };
  },
  async signedGetUrl(path) {
    return { url: `https://storage.test/${path}?get`, expiresAt: Date.now() + 1000 };
  },
  async delete(paths) {
    deletedPaths.push(...paths);
  },
};

function rebuild(overrides: Partial<Limits> = {}, extra: { push?: PushSender; pushWindowMs?: number; trustProxyHops?: number } = {}) {
  currentLimits = { ...defaultLimits(), ...overrides };
  app = buildApp({ pool, storage, limits: currentLimits, keys: testKeys, ...extra });
}

beforeAll(async () => {
  dataDir = mkdtempSync(join(tmpdir(), "c2-pg-"));
  const port = 15432 + Math.floor(Math.random() * 1000);
  embedded = new EmbeddedPostgres({ databaseDir: dataDir, user: "postgres", password: "postgres", port, persistent: false, onLog: () => {} });
  await embedded.initialise();
  await embedded.start();
  await embedded.createDatabase("c2test");
  pool = new pg.Pool({ connectionString: `postgres://postgres:postgres@localhost:${port}/c2test`, max: 4 });
  expect(await migrate(pool)).toEqual(["001_init.sql", "002_usernames.sql", "003_hardening.sql", "004_contacts.sql", "005_folders.sql", "006_authenticators.sql", "007_member_access.sql", "008_origins.sql", "009_passwordless.sql", "010_push.sql", "011_push_sources.sql", "012_shares.sql", "013_origin_identity.sql"]);
  expect(await migrate(pool)).toEqual([]);
}, 120_000);

afterAll(async () => {
  await app?.close();
  await pool?.end();
  await embedded?.stop();
  rmSync(dataDir, { recursive: true, force: true });
});

beforeEach(async () => {
  await pool.query("TRUNCATE users, sessions, spaces, space_members, items, blobs, invites, signup_codes, auth_attempts, rate_buckets, used_id_tokens CASCADE");
  deletedPaths.length = 0;
  rebuild();
});

// MARK: Helpers

interface TestUser {
  uid: string;
  email: string;
  password: string;
  token: string;
  id: cc.KeyPair;
  ak: Buffer;
  personalSpaceId: string;
  personalKey: Buffer;
}

const b64 = (b: Buffer) => b.toString("base64");
const ITERATIONS = 100_000; // the server's floor; keeps tests fast

async function call(user: TestUser | string | null, method: string, url: string, body?: unknown, ip = "10.0.0.1") {
  const token = typeof user === "string" ? user : user?.token;
  const res = await app.inject({
    method: method as "GET",
    url,
    headers: { ...(token ? { authorization: `Bearer ${token}` } : {}), "x-forwarded-for": ip },
    ...(body === undefined ? {} : { payload: body as object }),
  });
  return { status: res.statusCode, body: res.body ? res.json() : undefined, headers: res.headers };
}

/** Signs up exactly as a client would: password-derived keys, client-chosen uid, only authKey sent. */
async function signUp(name: string, password = "pw-" + name, extra: Record<string, unknown> = {}): Promise<TestUser> {
  const { res, user } = await trySignUp(name, password, extra);
  expect(res.status).toBe(201);
  expect(res.body.account.email).toBe(user.email);
  return { ...user, token: res.body.token };
}

async function trySignUp(name: string, password = "pw-" + name, extra: Record<string, unknown> = {}) {
  const uid = randomUUID();
  const email = `${name}-${uid.slice(0, 6)}@example.com`;
  const salt = randomBytes(16);
  const keys = cc.passwordKeys(password, salt, ITERATIONS);
  const ak = randomBytes(32);
  const id = cc.keyPair();
  const personalSpaceId = randomUUID();
  const personalKey = randomBytes(32);
  const res = await call(null, "POST", "/v1/auth/signup", {
    email: `  ${email.toUpperCase()} `,
    authKey: b64(keys.authKey),
    kdf: { salt: b64(salt), iterations: ITERATIONS },
    uid,
    wrappedAccountKey: b64(cc.aeadSeal(keys.wrapKey, ak, cc.aad.accountKey(uid))),
    publicKey: b64(id.pub),
    wrappedPrivateKey: b64(cc.aeadSeal(ak, id.priv, cc.aad.privateKey(uid))),
    personalSpace: { id: personalSpaceId, wrappedKey: b64(cc.wrapSpaceKey(personalKey, personalSpaceId, uid, id.pub)) },
    deviceName: "test",
    // Sign-up is invite-only: unless the test brings its own, use a fresh operator code.
    ...("signupCode" in extra || "groupInviteId" in extra ? {} : { signupCode: (await issueSignupCode(pool, null)).code }),
    ...extra,
  });
  return { res, user: { uid, email, password, id, ak, personalSpaceId, personalKey } };
}

/** A second device: prelogin, derive, login. */
async function logIn(email: string, password: string, ip?: string) {
  const pre = await call(null, "POST", "/v1/auth/prelogin", { email }, ip);
  expect(pre.status).toBe(200);
  const keys = cc.passwordKeys(password, Buffer.from(pre.body.kdf.salt, "base64"), pre.body.kdf.iterations);
  return { ...(await call(null, "POST", "/v1/auth/login", { email, authKey: b64(keys.authKey) }, ip)), keys };
}

function sealItem(sk: Buffer, spaceId: string, itemId: string, category: string, payload: object) {
  return b64(cc.aeadSeal(cc.itemKey(sk), Buffer.from(JSON.stringify(payload)), cc.aad.item(spaceId, itemId, category)));
}

async function putItem(
  user: TestUser,
  spaceId: string,
  sk: Buffer,
  opts: { id?: string; category?: string; sortAt?: number; updatedAt?: number; blobIds?: string[]; payload?: object } = {},
) {
  const id = opts.id ?? randomUUID();
  const category = opts.category ?? "history";
  const res = await call(user, "PUT", `/v1/spaces/${spaceId}/items/${id}`, {
    category,
    sortAt: opts.sortAt ?? Date.now(),
    updatedAt: opts.updatedAt ?? Date.now(),
    ciphertext: sealItem(sk, spaceId, id, category, opts.payload ?? { v: 1, type: "clip", kind: "text", text: "hi" }),
    blobIds: opts.blobIds ?? [],
  });
  return { id, ...res };
}

async function createGroup(owner: TestUser, name = "Team") {
  const id = randomUUID();
  const sk = randomBytes(32);
  const res = await call(owner, "POST", "/v1/groups", {
    id,
    encryptedName: b64(cc.aeadSeal(cc.nameKey(sk), Buffer.from(name), cc.aad.name(id))),
    wrappedKey: b64(cc.wrapSpaceKey(sk, id, owner.uid, owner.id.pub)),
  });
  expect(res.status).toBe(201);
  return { id, sk };
}

async function createInvite(owner: TestUser, group: { id: string; sk: Buffer }) {
  const codeBytes = randomBytes(16);
  const res = await call(owner, "POST", `/v1/groups/${group.id}/invites`, {
    inviteId: cc.inviteId(codeBytes),
    sealedKey: b64(cc.aeadSeal(cc.inviteKey(codeBytes), group.sk, cc.inviteAad(group.id))),
  });
  return { code: cc.formatInviteCode(codeBytes), ...res };
}

/** The invitee side: parse the code, fetch, open the space key, wrap it to yourself, accept. */
async function redeem(member: TestUser, code: string) {
  const codeBytes = cc.parseInviteCode(code);
  if (!codeBytes) throw new Error("bad code");
  const fetched = await call(member, "GET", `/v1/invites/${cc.inviteId(codeBytes)}`);
  if (fetched.status !== 200) return fetched;
  const sk = cc.aeadOpen(cc.inviteKey(codeBytes), Buffer.from(fetched.body.sealedKey, "base64"), cc.inviteAad(fetched.body.spaceId));
  return call(member, "POST", `/v1/invites/${cc.inviteId(codeBytes)}/accept`, {
    wrappedKey: b64(cc.wrapSpaceKey(sk, fetched.body.spaceId, member.uid, member.id.pub)),
  });
}

async function invite(owner: TestUser, group: { id: string; sk: Buffer }, member: TestUser) {
  const created = await createInvite(owner, group);
  expect(created.status).toBe(201);
  return redeem(member, created.code);
}

/** The authKey a client would derive again for a password check (account deletion). */
async function authKeyOf(user: TestUser) {
  const pre = await call(null, "POST", "/v1/auth/prelogin", { email: user.email });
  return b64(cc.passwordKeys(user.password, Buffer.from(pre.body.kdf.salt, "base64"), ITERATIONS).authKey);
}

/** An item of exactly `bytes` ciphertext bytes; the server never looks inside. */
function rawPut(user: TestUser, spaceId: string, bytes: number, opts: { id?: string; category?: string; updatedAt?: number } = {}) {
  const now = Date.now();
  return call(user, "PUT", `/v1/spaces/${spaceId}/items/${opts.id ?? randomUUID()}`, {
    category: opts.category ?? "pinned",
    sortAt: now,
    updatedAt: opts.updatedAt ?? now,
    ciphertext: b64(randomBytes(bytes)),
    blobIds: [],
  });
}

/** Auth limits use fixed one-minute windows in Postgres; don't start a counting test in a window's last 3 s (it takes well under 1 s). */
async function freshAuthWindow() {
  const intoMinute = Date.now() % 60_000;
  if (intoMinute > 57_000) await new Promise((r) => setTimeout(r, 60_000 - intoMinute + 100));
}

/** True once some query in this database waits on a lock, false after ~5 s. */
async function waitForLockWait() {
  for (let i = 0; i < 200; i++) {
    const waiting = await pool.query("SELECT 1 FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND datname = current_database()");
    if (waiting.rowCount) return true;
    await new Promise((r) => setTimeout(r, 25));
  }
  return false;
}

// MARK: Tests

describe("migrations", () => {
  const scratchDb = async (name: string) => {
    await pool.query(`DROP DATABASE IF EXISTS ${name}`);
    await pool.query(`CREATE DATABASE ${name}`);
    const url = new URL(pool.options.connectionString!);
    url.pathname = `/${name}`;
    return new pg.Pool({ connectionString: url.toString(), max: 2 });
  };

  it("rolls back a failing migration completely", async () => {
    const db = await scratchDb("c2_migrate_fail");
    const dir = mkdtempSync(join(tmpdir(), "c2-mig-"));
    writeFileSync(join(dir, "001_ok.sql"), "CREATE TABLE a (id int);");
    writeFileSync(join(dir, "002_bad.sql"), "CREATE TABLE b (id int); CREATE SEQUENCE s; CREATE TABLE a (id int);");
    await expect(migrate(db, dir)).rejects.toThrow(/002_bad\.sql failed and was rolled back/);
    const tables = await db.query("SELECT relname FROM pg_class WHERE relname IN ('a', 'b', 's') ORDER BY relname");
    expect(tables.rows.map((r) => r.relname)).toEqual(["a"]);
    expect((await db.query("SELECT name FROM schema_migrations")).rows).toEqual([{ name: "001_ok.sql" }]);
    await db.end();
    rmSync(dir, { recursive: true, force: true });
  });

  it("refuses to start when an applied migration was edited", async () => {
    const db = await scratchDb("c2_migrate_edit");
    const dir = mkdtempSync(join(tmpdir(), "c2-mig-"));
    cpSync(join(import.meta.dirname, "../migrations/001_init.sql"), join(dir, "001_init.sql"));
    expect(await migrate(db, dir)).toEqual(["001_init.sql"]);
    // Rows from before checksums existed adopt the current file rather than failing.
    await db.query("UPDATE schema_migrations SET checksum = NULL");
    expect(await migrate(db, dir)).toEqual([]);
    writeFileSync(join(dir, "001_init.sql"), "-- edited\n", { flag: "a" });
    await expect(migrate(db, dir)).rejects.toThrow(/001_init\.sql was edited after it was applied/);
    await db.end();
    rmSync(dir, { recursive: true, force: true });
  });
});

describe("auth", () => {
  it("rejects missing and unknown session tokens", async () => {
    expect((await call(null, "GET", "/v1/account")).status).toBe(401);
    expect((await call("garbage", "GET", "/v1/account")).body.error).toBe("unauthenticated");
    expect((await call(null, "GET", "/health")).status).toBe(200);
  });

  it("logs in from a second device with only the password and unlocks the keys", async () => {
    const alice = await signUp("alice", "hunter2");
    const res = await logIn(alice.email.toUpperCase(), "hunter2");
    expect(res.status).toBe(200);
    expect(res.body.token).not.toBe(alice.token);
    expect(res.body.expiresAt).toBeGreaterThan(Date.now() + 29 * 86_400_000);
    const account = res.body.account;
    expect(account).toMatchObject({ uid: alice.uid, personalSpaceId: alice.personalSpaceId });

    const ak = cc.aeadOpen(res.keys.wrapKey, Buffer.from(account.wrappedAccountKey, "base64"), cc.aad.accountKey(alice.uid));
    expect(ak.equals(alice.ak)).toBe(true);
    const priv = cc.aeadOpen(ak, Buffer.from(account.wrappedPrivateKey, "base64"), cc.aad.privateKey(alice.uid));
    const personal = (await call(res.body.token, "GET", "/v1/spaces")).body.spaces[0];
    expect(personal).toMatchObject({ kind: "personal", role: "owner", memberCount: 1, encryptedName: null });
    const sk = cc.unwrapSpaceKey(Buffer.from(personal.wrappedKey, "base64"), personal.id, { uid: alice.uid, priv, pub: alice.id.pub });
    expect(sk.equals(alice.personalKey)).toBe(true);

    // The server never stored anything that decrypts the account key.
    const { rows } = await pool.query("SELECT auth_hash, auth_salt FROM users WHERE uid = $1", [alice.uid]);
    expect(rows[0].auth_hash.equals(res.keys.authKey)).toBe(false);
  });

  it("refuses wrong passwords and unknown emails the same way", async () => {
    const alice = await signUp("alice", "right");
    const wrong = await logIn(alice.email, "wrong");
    expect(wrong.status).toBe(401);
    expect(wrong.body.error).toBe("invalid_credentials");
    const unknown = await logIn("nobody@example.com", "whatever");
    expect(unknown.status).toBe(401);
    expect(unknown.body.error).toBe("invalid_credentials");
  });

  it("answers prelogin for unknown emails with a stable fake salt", async () => {
    const alice = await signUp("alice");
    const real = await call(null, "POST", "/v1/auth/prelogin", { email: alice.email });
    expect(real.body.kdf).toMatchObject({ alg: "pbkdf2-sha256", iterations: ITERATIONS });
    const fake1 = await call(null, "POST", "/v1/auth/prelogin", { email: "ghost@example.com" });
    const fake2 = await call(null, "POST", "/v1/auth/prelogin", { email: " GHOST@example.com " });
    const other = await call(null, "POST", "/v1/auth/prelogin", { email: "ghost2@example.com" });
    expect(fake1.body.kdf.iterations).toBe(600_000);
    expect(Buffer.from(fake1.body.kdf.salt, "base64")).toHaveLength(16);
    expect(fake2.body.kdf.salt).toBe(fake1.body.kdf.salt);
    expect(other.body.kdf.salt).not.toBe(fake1.body.kdf.salt);
    // The HMAC key survives a restart.
    rebuild();
    expect((await call(null, "POST", "/v1/auth/prelogin", { email: "ghost@example.com" })).body.kdf.salt).toBe(fake1.body.kdf.salt);
  });

  it("logs out one session only", async () => {
    const alice = await signUp("alice");
    const second = (await logIn(alice.email, alice.password)).body.token;
    expect((await call(alice, "POST", "/v1/auth/logout")).status).toBe(204);
    expect((await call(alice, "GET", "/v1/account")).status).toBe(401);
    expect((await call(second, "GET", "/v1/account")).status).toBe(200);
  });

  it("expires idle sessions and slides active ones", async () => {
    const alice = await signUp("alice");
    await pool.query("UPDATE sessions SET last_used_at = now() - interval '2 hours', expires_at = now() + interval '1 day'");
    expect((await call(alice, "GET", "/v1/account")).status).toBe(200);
    const { rows } = await pool.query<{ days: number }>("SELECT extract(day FROM expires_at - now())::int AS days FROM sessions");
    expect(rows[0]!.days).toBeGreaterThanOrEqual(29);
    await pool.query("UPDATE sessions SET expires_at = now() - interval '1 second'");
    expect((await call(alice, "GET", "/v1/account")).status).toBe(401);
  });

  it("changes the password, re-wraps the account key and revokes other sessions", async () => {
    const alice = await signUp("alice", "old-pass");
    const other = (await logIn(alice.email, "old-pass")).body.token;
    const pre = await call(null, "POST", "/v1/auth/prelogin", { email: alice.email });
    const oldKeys = cc.passwordKeys("old-pass", Buffer.from(pre.body.kdf.salt, "base64"), ITERATIONS);
    const salt = randomBytes(16);
    const newKeys = cc.passwordKeys("new-pass", salt, ITERATIONS);
    const body = {
      authKey: b64(oldKeys.authKey),
      newAuthKey: b64(newKeys.authKey),
      kdf: { salt: b64(salt), iterations: ITERATIONS },
      wrappedAccountKey: b64(cc.aeadSeal(newKeys.wrapKey, alice.ak, cc.aad.accountKey(alice.uid))),
    };
    expect((await call(alice, "PUT", "/v1/account/password", { ...body, authKey: b64(newKeys.authKey) })).status).toBe(401);
    expect((await call(alice, "PUT", "/v1/account/password", body)).status).toBe(204);
    expect((await call(alice, "GET", "/v1/account")).status).toBe(200);
    expect((await call(other, "GET", "/v1/account")).status).toBe(401);
    expect((await logIn(alice.email, "old-pass")).status).toBe(401);
    const fresh = await logIn(alice.email, "new-pass");
    expect(fresh.status).toBe(200);
    const ak = cc.aeadOpen(fresh.keys.wrapKey, Buffer.from(fresh.body.account.wrappedAccountKey, "base64"), cc.aad.accountKey(alice.uid));
    expect(ak.equals(alice.ak)).toBe(true);
  });

  it("refuses a taken email and weak KDF settings", async () => {
    const alice = await signUp("alice");
    const base = {
      authKey: b64(randomBytes(32)),
      kdf: { salt: b64(randomBytes(16)), iterations: ITERATIONS },
      uid: randomUUID(),
      wrappedAccountKey: b64(randomBytes(60)),
      publicKey: b64(cc.keyPair().pub),
      wrappedPrivateKey: b64(randomBytes(61)),
      personalSpace: { id: randomUUID(), wrappedKey: b64(randomBytes(126)) },
      signupCode: (await issueSignupCode(pool, null)).code,
    };
    expect((await call(null, "POST", "/v1/auth/signup", { ...base, email: alice.email.toUpperCase() })).status).toBe(409);
    const weak = await call(null, "POST", "/v1/auth/signup", { ...base, email: "weak@example.com", kdf: { ...base.kdf, iterations: 1000 } });
    expect(weak.status).toBe(400);
    expect((await call(null, "POST", "/v1/auth/signup", { ...base, email: "not-an-email" })).status).toBe(400);
  });

  it("rate limits auth per email and per IP, and requests per user", async () => {
    await freshAuthWindow();
    rebuild({ authPerMinutePerEmail: 3, authPerMinutePerIp: 5 });
    for (let i = 0; i < 3; i++) expect((await call(null, "POST", "/v1/auth/prelogin", { email: "a@example.com" })).status).toBe(200);
    const byEmail = await call(null, "POST", "/v1/auth/prelogin", { email: "a@example.com" }, "10.9.9.9");
    expect(byEmail.status).toBe(429);
    expect(Number(byEmail.headers["retry-after"])).toBeGreaterThan(0);
    for (let i = 0; i < 2; i++) expect((await call(null, "POST", "/v1/auth/prelogin", { email: `b${i}@example.com` })).status).toBe(200);
    expect((await call(null, "POST", "/v1/auth/prelogin", { email: "c@example.com" })).status).toBe(429);
    expect((await call(null, "POST", "/v1/auth/prelogin", { email: "c@example.com" }, "10.0.0.2")).status).toBe(200);

    rebuild({ requestsPerMinute: 3 });
    const alice = await signUp("alice");
    for (let i = 0; i < 3; i++) expect((await call(alice, "GET", "/v1/account")).status).toBe(200);
    expect((await call(alice, "GET", "/v1/account")).status).toBe(429);
    // Another device of the same account has its own allowance.
    const second = await logIn(alice.email, alice.password, "10.0.0.9");
    expect(second.status).toBe(200);
    expect((await call(second.body.token, "GET", "/v1/account")).status).toBe(200);
  });
});

describe("account", () => {
  it("requires the password to delete the account", async () => {
    const alice = await signUp("alice", "pw");
    expect((await call(alice, "DELETE", "/v1/account", { authKey: b64(randomBytes(32)) })).status).toBe(401);
    expect((await call(alice, "GET", "/v1/account")).status).toBe(200);
  });

  it("deletes everything owned, including blobs of owned groups", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const group = await createGroup(alice);
    expect((await invite(alice, group, bob)).status).toBe(201);
    const blobId = randomUUID();
    expect((await call(alice, "POST", `/v1/spaces/${group.id}/blobs`, { id: blobId, size: 10 })).status).toBe(200);
    expect((await putItem(alice, group.id, group.sk, { blobIds: [blobId] })).status).toBe(200);
    const pre = await call(null, "POST", "/v1/auth/prelogin", { email: alice.email });
    const keys = cc.passwordKeys(alice.password, Buffer.from(pre.body.kdf.salt, "base64"), ITERATIONS);
    expect((await call(alice, "DELETE", "/v1/account", { authKey: b64(keys.authKey) })).status).toBe(204);
    expect(deletedPaths).toEqual([`${group.id}/${blobId}`]);
    expect((await call(alice, "GET", "/v1/account")).status).toBe(401);
    expect((await logIn(alice.email, alice.password)).status).toBe(401);
    expect((await call(bob, "GET", "/v1/spaces")).body.spaces).toHaveLength(1);
  });
});

describe("usernames", () => {
  it("signs up with or without a username and returns it on every account", async () => {
    const plain = await signUp("plain");
    expect((await call(plain, "GET", "/v1/account")).body.username).toBeNull();

    const { res, user } = await trySignUp("named", "pw", { username: "  Jürgen_K.  " });
    expect(res.status).toBe(201);
    expect(res.body.account.username).toBe("Jürgen_K.");
    expect((await call(res.body.token, "GET", "/v1/account")).body.username).toBe("Jürgen_K.");
    expect((await logIn(user.email, "pw")).body.account.username).toBe("Jürgen_K.");
  });

  it("rejects invalid usernames with 400", async () => {
    for (const bad of ["ab", "_alice", ".alice", "-alice", "a".repeat(25), "al ice", "al@ice", "ali😀", "", "   "]) {
      const { res } = await trySignUp("bad", "pw", { username: bad });
      expect(res.status, bad).toBe(400);
      expect(res.body.error).toBe("invalid");
    }
    for (const good of ["abc", "a".repeat(24), "9lives", "名前です", "a-b.c_d"]) {
      expect((await trySignUp("good", "pw", { username: good })).res.status, good).toBe(201);
    }
    const alice = await signUp("alice");
    expect((await call(alice, "PUT", "/v1/account/username", { username: "x" })).status).toBe(400);
    expect((await call(alice, "PUT", "/v1/account/username", {})).status).toBe(400);
  });

  it("refuses a taken username case-insensitively on signup and change", async () => {
    await signUp("alice", "pw", { username: "Alice" });
    const { res } = await trySignUp("alice2", "pw", { username: "aLiCe" });
    expect(res.status).toBe(409);
    expect(res.body).toEqual({ error: "username_taken", message: "That username is taken" });
    expect((await pool.query("SELECT 1 FROM users WHERE email LIKE 'alice2-%'")).rowCount).toBe(0);

    const bob = await signUp("bob");
    const taken = await call(bob, "PUT", "/v1/account/username", { username: "ALICE" });
    expect(taken.status).toBe(409);
    expect(taken.body.error).toBe("username_taken");
    expect((await call(bob, "GET", "/v1/account")).body.username).toBeNull();
  });

  it("maps a racing unique-index hit to username_taken, not the email conflict", async () => {
    // An uncommitted insert of the same name: signup's explicit check can't see it, so its own INSERT
    // waits on the unique index and fails once the other transaction commits.
    const blocker = await pool.connect();
    try {
      await blocker.query("BEGIN");
      await blocker.query(
        `INSERT INTO users (uid, email, username, auth_salt, auth_hash, kdf_salt, kdf_iterations, wrapped_account_key, public_key, wrapped_private_key, personal_space_id)
         VALUES ($1, 'racer@example.com', 'Racer', '\\x00', '\\x00', '\\x00', 1, '\\x00', '\\x00', '\\x00', $2)`,
        [randomUUID(), randomUUID()],
      );
      const pending = trySignUp("carol", "pw", { username: "racer" });
      for (let i = 0; i < 200; i++) {
        const waiting = await pool.query("SELECT 1 FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND query LIKE 'INSERT INTO users%'");
        if (waiting.rowCount) break;
        await new Promise((r) => setTimeout(r, 25));
      }
      await blocker.query("COMMIT");
      const { res } = await pending;
      expect(res.status).toBe(409);
      expect(res.body.error).toBe("username_taken");
    } finally {
      blocker.release();
    }
  });

  it("changes the username and GET /v1/account reflects it", async () => {
    const alice = await signUp("alice", "pw", { username: "alice" });
    const res = await call(alice, "PUT", "/v1/account/username", { username: " Alice.W " });
    expect(res.status).toBe(200);
    expect(res.body).toEqual({ username: "Alice.W" });
    expect((await call(alice, "GET", "/v1/account")).body.username).toBe("Alice.W");
    expect((await call(null, "PUT", "/v1/account/username", { username: "nobody" })).status).toBe(401);
    // The old name is free again.
    expect((await trySignUp("other", "pw", { username: "alice" })).res.status).toBe(201);
  });

  it("lists space members by username, falling back to the email's local part", async () => {
    const alice = await signUp("alice", "pw", { username: "Alice" });
    const bob = await signUp("bob");
    const personal = (await call(alice, "GET", "/v1/spaces")).body.spaces;
    expect(personal).toHaveLength(1);
    expect(personal[0].members).toEqual([{ uid: alice.uid, name: "Alice" }]);

    const group = await createGroup(alice);
    const created = await call(alice, "POST", "/v1/groups", { id: randomUUID(), encryptedName: b64(randomBytes(40)), wrappedKey: b64(randomBytes(126)) });
    expect(created.body.members).toEqual([{ uid: alice.uid, name: "Alice" }]);
    const accepted = await invite(alice, group, bob);
    const expected = [
      { uid: alice.uid, name: "Alice" },
      { uid: bob.uid, name: bob.email.split("@")[0] },
    ];
    expect(accepted.body.members).toEqual(expected);
    for (const user of [alice, bob]) {
      const spaces = (await call(user, "GET", "/v1/spaces")).body.spaces;
      expect(spaces.find((s: { id: string }) => s.id === group.id).members).toEqual(expected);
    }
    // Bob's personal space shows only Bob.
    const bobPersonal = (await call(bob, "GET", "/v1/spaces")).body.spaces.find((s: { kind: string }) => s.kind === "personal");
    expect(bobPersonal.members).toEqual([{ uid: bob.uid, name: bob.email.split("@")[0] }]);

    await call(bob, "PUT", "/v1/account/username", { username: "bobby" });
    const after = (await call(alice, "GET", "/v1/spaces")).body.spaces.find((s: { id: string }) => s.id === group.id);
    expect(after.members[1]).toEqual({ uid: bob.uid, name: "bobby" });
  });

  it("lists group members with usernames and names but no emails", async () => {
    const alice = await signUp("alice", "pw", { username: "Alice" });
    const bob = await signUp("bob");
    const group = await createGroup(alice);
    await invite(alice, group, bob);
    const res = await call(bob, "GET", `/v1/groups/${group.id}/members`);
    expect(res.body.members).toEqual([
      { uid: alice.uid, username: "Alice", name: "Alice", role: "owner", canSend: true, canSeeSecrets: true },
      { uid: bob.uid, username: null, name: bob.email.split("@")[0], role: "member", canSend: true, canSeeSecrets: true },
    ]);
    expect(JSON.stringify(res.body)).not.toContain("@");
  });
});

describe("groups", () => {
  it("shares a space key so another member can read items", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const group = await createGroup(alice, "Wien");
    expect((await invite(alice, group, bob)).status).toBe(201);
    expect((await invite(alice, group, bob)).status).toBe(409);
    const item = await putItem(alice, group.id, group.sk, { payload: { v: 1, type: "clip", kind: "text", text: "shared!" } });
    expect(item.status).toBe(200);

    const bobSpaces = (await call(bob, "GET", "/v1/spaces")).body.spaces;
    const shared = bobSpaces.find((s: { kind: string }) => s.kind === "group");
    expect(shared).toMatchObject({ id: group.id, role: "member", ownerUid: alice.uid, memberCount: 2 });
    const sk = cc.unwrapSpaceKey(Buffer.from(shared.wrappedKey, "base64"), group.id, { uid: bob.uid, ...bob.id });
    expect(cc.aeadOpen(cc.nameKey(sk), Buffer.from(shared.encryptedName, "base64"), cc.aad.name(group.id)).toString()).toBe("Wien");
    const changes = (await call(bob, "GET", `/v1/spaces/${group.id}/changes?since=0`)).body;
    expect(changes.items).toHaveLength(1);
    const plain = cc.aeadOpen(cc.itemKey(sk), Buffer.from(changes.items[0].ciphertext, "base64"), cc.aad.item(group.id, item.id, "history"));
    expect(JSON.parse(plain.toString()).text).toBe("shared!");

    const members = (await call(bob, "GET", `/v1/groups/${group.id}/members`)).body.members;
    expect(members.map((m: { role: string }) => m.role)).toEqual(["owner", "member"]);
  });

  it("enforces owner-only actions, leaving, and access after removal", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const carol = await signUp("carol");
    const group = await createGroup(alice);
    await invite(alice, group, bob);

    expect((await createInvite(bob, group)).status).toBe(403);
    expect((await call(bob, "GET", `/v1/groups/${group.id}/invites`)).status).toBe(403);
    expect((await call(bob, "PATCH", `/v1/groups/${group.id}`, { encryptedName: b64(randomBytes(40)) })).status).toBe(403);
    expect((await call(bob, "DELETE", `/v1/groups/${group.id}`)).status).toBe(403);
    expect((await call(carol, "GET", `/v1/spaces/${group.id}/changes`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/groups/${group.id}/members/${alice.uid}`)).status).toBe(400);

    expect((await call(bob, "DELETE", `/v1/groups/${group.id}/members/${bob.uid}`)).status).toBe(204);
    expect((await call(bob, "GET", `/v1/spaces/${group.id}/changes`)).status).toBe(404);
    expect((await putItem(bob, group.id, group.sk)).status).toBe(404);

    await invite(alice, group, carol);
    expect((await call(alice, "DELETE", `/v1/groups/${group.id}/members/${carol.uid}`)).status).toBe(204);
    expect((await call(carol, "GET", "/v1/spaces")).body.spaces).toHaveLength(1);
  });

  it("can't touch someone else's personal space", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    expect((await call(bob, "GET", `/v1/spaces/${alice.personalSpaceId}/changes`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/groups/${alice.personalSpaceId}`)).status).toBe(404);
    expect((await createInvite(alice, { id: alice.personalSpaceId, sk: alice.personalKey })).status).toBe(404);
    expect((await createInvite(bob, { id: alice.personalSpaceId, sk: alice.personalKey })).status).toBe(404);
  });

  it("limits owned groups and members", async () => {
    rebuild({ groupsOwned: 1, membersPerGroup: 2 });
    const alice = await signUp("alice");
    const group = await createGroup(alice);
    const second = await call(alice, "POST", "/v1/groups", { id: randomUUID(), encryptedName: b64(randomBytes(40)), wrappedKey: b64(randomBytes(126)) });
    expect(second.body.error).toBe("quota_exceeded");
    await invite(alice, group, await signUp("bob"));
    expect((await invite(alice, group, await signUp("carol"))).body.error).toBe("quota_exceeded");
  });

});

describe("invites", () => {
  it("are single use, revocable, listed for the owner and never reveal the code", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const carol = await signUp("carol");
    const group = await createGroup(alice, "Wien");
    const created = await createInvite(alice, group);
    expect(created.status).toBe(201);
    expect(created.code).toMatch(/^[A-Z2-7]{4}(-[A-Z2-7]{4}){5}-[A-Z2-7]{2}$/);
    expect(created.body.expiresAt).toBeGreaterThan(Date.now() + 6.9 * 86_400_000);

    const pending = (await call(alice, "GET", `/v1/groups/${group.id}/invites`)).body.invites;
    expect(pending).toHaveLength(1);
    const { rows } = await pool.query("SELECT id FROM invites");
    expect(JSON.stringify(rows)).not.toContain(created.code.replace(/-/g, ""));

    // Typed sloppily: lowercase, spaces instead of dashes.
    expect((await redeem(bob, created.code.toLowerCase().replace(/-/g, " "))).status).toBe(201);
    expect((await redeem(carol, created.code)).status).toBe(404);
    expect((await call(alice, "GET", `/v1/groups/${group.id}/invites`)).body.invites).toHaveLength(0);

    const revoked = await createInvite(alice, group);
    const revokedId = cc.inviteId(cc.parseInviteCode(revoked.code)!);
    expect((await call(alice, "DELETE", `/v1/groups/${group.id}/invites/${revokedId}`)).status).toBe(204);
    expect((await redeem(carol, revoked.code)).status).toBe(404);
  });

  it("expire after 7 days and unknown codes are 404", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const group = await createGroup(alice);
    const created = await createInvite(alice, group);
    await pool.query("UPDATE invites SET expires_at = now() - interval '1 second'");
    expect((await redeem(bob, created.code)).status).toBe(404);
    expect((await call(bob, "GET", `/v1/invites/${"0".repeat(64)}`)).status).toBe(404);
    expect((await call(bob, "GET", "/v1/invites/not-hex")).status).toBe(400);
  });

  it("limits pending invites and invite attempts", async () => {
    rebuild({ pendingInvitesPerGroup: 2, invitesPerMinute: 3 });
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const group = await createGroup(alice);
    await createInvite(alice, group);
    await createInvite(alice, group);
    expect((await createInvite(alice, group)).body.error).toBe("quota_exceeded");
    for (let i = 0; i < 3; i++) expect((await call(bob, "GET", `/v1/invites/${randomBytes(32).toString("hex")}`)).status).toBe(404);
    expect((await call(bob, "GET", `/v1/invites/${randomBytes(32).toString("hex")}`)).status).toBe(429);
  });
});

describe("items", () => {
  it("pages changes in seq order and resumes from a cursor", async () => {
    const alice = await signUp("alice");
    const ids: string[] = [];
    for (let i = 0; i < 5; i++) ids.push((await putItem(alice, alice.personalSpaceId, alice.personalKey, { sortAt: i })).id);
    const first = (await call(alice, "GET", `/v1/spaces/${alice.personalSpaceId}/changes?since=0&limit=2`)).body;
    expect(first.items.map((i: { id: string }) => i.id)).toEqual(ids.slice(0, 2));
    expect(first.hasMore).toBe(true);
    const rest = (await call(alice, "GET", `/v1/spaces/${alice.personalSpaceId}/changes?since=${first.nextSince}`)).body;
    expect(rest.items.map((i: { id: string }) => i.id)).toEqual(ids.slice(2));
    expect(rest.hasMore).toBe(false);
    const none = (await call(alice, "GET", `/v1/spaces/${alice.personalSpaceId}/changes?since=${rest.nextSince}`)).body;
    expect(none).toMatchObject({ items: [], nextSince: rest.nextSince, hasMore: false, resetRequired: false });
  });

  it("is last-write-wins on updatedAt and re-sequences changes", async () => {
    const alice = await signUp("alice");
    const space = alice.personalSpaceId;
    const item = await putItem(alice, space, alice.personalKey, { updatedAt: 1000 });
    const older = await putItem(alice, space, alice.personalKey, { id: item.id, updatedAt: 999 });
    expect(older.status).toBe(409);
    expect(older.body.current).toMatchObject({ id: item.id, updatedAt: 1000, deleted: null });
    const same = await putItem(alice, space, alice.personalKey, { id: item.id, updatedAt: 1000, category: "pinned" });
    expect(same.status).toBe(200);
    expect(same.body.seq).toBeGreaterThan(item.body.seq);
    const changes = (await call(alice, "GET", `/v1/spaces/${space}/changes`)).body.items;
    expect(changes).toHaveLength(1);
    expect(changes[0]).toMatchObject({ category: "pinned", authorUid: alice.uid });
  });

  it("keeps folders in a group as their own category", async () => {
    const alice = await signUp("alice");
    const group = await createGroup(alice);
    const folder = await putItem(alice, group.id, group.sk, {
      category: "folder",
      payload: { v: 1, type: "folder", name: "Trip", createdAt: 1, updatedAt: 1 },
    });
    expect(folder.status).toBe(200);
    const inside = await putItem(alice, group.id, group.sk, {
      category: "pinned",
      payload: { v: 1, type: "clip", kind: "text", text: "hi", isPinned: true, folder: folder.id },
    });
    expect(inside.status).toBe(200);
    const changes = (await call(alice, "GET", `/v1/spaces/${group.id}/changes`)).body.items;
    expect(changes.map((i: { category: string }) => i.category).sort()).toEqual(["folder", "pinned"]);
    const bogus = await putItem(alice, group.id, group.sk, { category: "album" });
    expect(bogus.status).toBe(400);
  });

  it("keeps origins in the personal space only, with their documents as blobs", async () => {
    const alice = await signUp("alice");
    const space = alice.personalSpaceId;
    const doc = randomUUID();
    expect((await call(alice, "POST", `/v1/spaces/${space}/blobs`, { id: doc, size: 64 })).status).toBe(200);
    const payload = {
      v: 1, type: "origin", name: "Acme Logistik", domains: ["acme-logistik.at"], createdAt: 1, updatedAt: 1,
      documents: [{ id: doc, name: "Contract.pdf", size: 10, addedAt: 1 }],
    };
    const origin = await putItem(alice, space, alice.personalKey, { category: "origin", payload, blobIds: [doc], updatedAt: 1000 });
    expect(origin.status).toBe(200);
    const [item] = (await call(alice, "GET", `/v1/spaces/${space}/changes`)).body.items;
    expect(item).toMatchObject({ id: origin.id, category: "origin", blobIds: [doc], deleted: null });
    const plain = cc.aeadOpen(cc.itemKey(alice.personalKey), Buffer.from(item.ciphertext, "base64"), cc.aad.item(space, origin.id, "origin"));
    expect(JSON.parse(plain.toString()).name).toBe("Acme Logistik");
    // Rewritten without the document: its blob goes.
    const again = await putItem(alice, space, alice.personalKey, {
      id: origin.id, category: "origin", payload: { ...payload, documents: [] }, updatedAt: 2000,
    });
    expect(again.status).toBe(200);
    expect(deletedPaths).toEqual([`${space}/${doc}`]);
    // Never in a group or an authenticator.
    const group = await createGroup(alice);
    expect((await putItem(alice, group.id, group.sk, { category: "origin", payload })).body.error).toBe("invalid");
    const auth = await createAuthenticator(alice);
    expect((await putItem(alice, auth.id, auth.sk, { category: "origin", payload })).body.error).toBe("invalid");
    // Deleting it is a plain tombstone.
    expect((await call(alice, "DELETE", `/v1/spaces/${space}/items/${origin.id}?updatedAt=3000`)).status).toBe(200);
  });

  it("writes tombstones, refuses stale deletes and is idempotent", async () => {
    const alice = await signUp("alice");
    const space = alice.personalSpaceId;
    const item = await putItem(alice, space, alice.personalKey, { updatedAt: 2000 });
    const stale = await call(alice, "DELETE", `/v1/spaces/${space}/items/${item.id}?updatedAt=1000`);
    expect(stale.status).toBe(409);
    const gone = await call(alice, "DELETE", `/v1/spaces/${space}/items/${item.id}?updatedAt=3000`);
    expect(gone.status).toBe(200);
    expect((await call(alice, "DELETE", `/v1/spaces/${space}/items/${item.id}?updatedAt=3000`)).body.seq).toBe(gone.body.seq);
    expect((await call(alice, "DELETE", `/v1/spaces/${space}/items/${randomUUID()}?updatedAt=1`)).body.seq).toBe(0);
    const [tomb] = (await call(alice, "GET", `/v1/spaces/${space}/changes`)).body.items;
    expect(tomb).toMatchObject({ id: item.id, deleted: "user", ciphertext: null, updatedAt: 3000 });
    // An older write can't resurrect it; a newer one can.
    expect((await putItem(alice, space, alice.personalKey, { id: item.id, updatedAt: 2500 })).status).toBe(409);
    expect((await putItem(alice, space, alice.personalKey, { id: item.id, updatedAt: 3500 })).status).toBe(200);
  });

  it("keeps the newest 200 history items, trims the rest with their blobs, and leaves pinned alone", async () => {
    rebuild({ historyPerSpace: 5 });
    const alice = await signUp("alice");
    const space = alice.personalSpaceId;
    const blobId = randomUUID();
    await call(alice, "POST", `/v1/spaces/${space}/blobs`, { id: blobId, size: 100 });
    const oldest = await putItem(alice, space, alice.personalKey, { sortAt: 1, blobIds: [blobId] });
    const pinned = await putItem(alice, space, alice.personalKey, { sortAt: 0, category: "pinned" });
    for (let i = 2; i <= 5; i++) expect((await putItem(alice, space, alice.personalKey, { sortAt: i })).body.trimmed).toEqual([]);
    const sixth = await putItem(alice, space, alice.personalKey, { sortAt: 6 });
    expect(sixth.body.trimmed).toEqual([oldest.id]);
    expect(deletedPaths).toEqual([`${space}/${blobId}`]);
    const items = (await call(alice, "GET", `/v1/spaces/${space}/changes`)).body.items;
    expect(items.find((i: { id: string }) => i.id === oldest.id)).toMatchObject({ deleted: "trimmed", blobIds: [] });
    expect(items.find((i: { id: string }) => i.id === pinned.id).deleted).toBeNull();
    // Something older than everything kept is trimmed straight away.
    expect((await putItem(alice, space, alice.personalKey, { sortAt: 0 })).body.trimmed).toHaveLength(1);
    const blobs = await pool.query("SELECT 1 FROM blobs");
    expect(blobs.rowCount).toBe(0);
  });

  it("enforces item size, storage and non-history quotas", async () => {
    rebuild({ itemBytes: 1000, userBytes: 2000, nonHistoryPerSpace: 2 });
    const alice = await signUp("alice");
    const space = alice.personalSpaceId;
    const big = await call(alice, "PUT", `/v1/spaces/${space}/items/${randomUUID()}`, {
      category: "history",
      sortAt: 1,
      updatedAt: 1,
      ciphertext: b64(randomBytes(1500)),
      blobIds: [],
    });
    expect(big.status).toBe(400);

    await putItem(alice, space, alice.personalKey, { category: "snippet" });
    const secret = await putItem(alice, space, alice.personalKey, { category: "secret" });
    expect((await putItem(alice, space, alice.personalKey, { category: "pinned" })).body.error).toBe("quota_exceeded");
    // Updating an existing non-history item doesn't count twice.
    expect((await putItem(alice, space, alice.personalKey, { id: secret.id, category: "secret" })).status).toBe(200);

    const blob = await call(alice, "POST", `/v1/spaces/${space}/blobs`, { id: randomUUID(), size: 1900 });
    expect(blob.body.error).toBe("quota_exceeded");
    expect((await call(alice, "POST", `/v1/spaces/${space}/blobs`, { id: randomUUID(), size: 10 ** 9 })).status).toBe(413);
  });

  it("requires blobs to be registered in the same space", async () => {
    const alice = await signUp("alice");
    const group = await createGroup(alice);
    const blobId = randomUUID();
    const reg = await call(alice, "POST", `/v1/spaces/${group.id}/blobs`, { id: blobId, size: 50 });
    expect(reg.body).toMatchObject({ method: "PUT", headers: { "x-goog-content-length-range": "0,50" } });
    expect((await call(alice, "POST", `/v1/spaces/${group.id}/blobs`, { id: blobId, size: 50 })).status).toBe(200);
    expect((await call(alice, "POST", `/v1/spaces/${group.id}/blobs`, { id: blobId, size: 51 })).status).toBe(409);
    expect((await putItem(alice, alice.personalSpaceId, alice.personalKey, { blobIds: [blobId] })).status).toBe(400);
    expect((await putItem(alice, group.id, group.sk, { blobIds: [blobId] })).status).toBe(200);
    expect((await call(alice, "GET", `/v1/spaces/${group.id}/blobs/${blobId}`)).body.url).toContain(`${group.id}/${blobId}`);
    expect((await call(alice, "GET", `/v1/spaces/${group.id}/blobs/${randomUUID()}`)).status).toBe(404);
  });

  it("asks clients behind the purge horizon to reset", async () => {
    const alice = await signUp("alice");
    const space = alice.personalSpaceId;
    const item = await putItem(alice, space, alice.personalKey);
    await call(alice, "DELETE", `/v1/spaces/${space}/items/${item.id}?updatedAt=${Date.now() + 1}`);
    await pool.query("UPDATE items SET deleted_at = now() - interval '100 days'");
    const cursor = item.body.seq;
    rebuild(); // fresh purge throttle
    const res = (await call(alice, "GET", `/v1/spaces/${space}/changes?since=${cursor}`)).body;
    expect(res.resetRequired).toBe(true);
    const full = (await call(alice, "GET", `/v1/spaces/${space}/changes?since=0`)).body;
    expect(full).toMatchObject({ items: [], resetRequired: false });
  });

  it("lets a full re-walk page past the purge horizon", async () => {
    const alice = await signUp("alice");
    const space = alice.personalSpaceId;
    const first = await putItem(alice, space, alice.personalKey);
    await putItem(alice, space, alice.personalKey);
    const gone = await putItem(alice, space, alice.personalKey);
    await call(alice, "DELETE", `/v1/spaces/${space}/items/${gone.id}?updatedAt=${Date.now() + 1}`);
    await pool.query("UPDATE items SET deleted_at = now() - interval '100 days' WHERE deleted IS NOT NULL");
    rebuild(); // fresh purge throttle
    // A client paging from 0 sits below the horizon after its first page: without `full` it would be sent back to 0.
    const behind = (await call(alice, "GET", `/v1/spaces/${space}/changes?since=${first.body.seq}`)).body;
    expect(behind.resetRequired).toBe(true);
    const page = (await call(alice, "GET", `/v1/spaces/${space}/changes?since=${first.body.seq}&full=1`)).body;
    expect(page.resetRequired).toBe(false);
    expect(page.items).toHaveLength(1);
  });

  it("rejects uppercase ids and unknown categories", async () => {
    const alice = await signUp("alice");
    const upper = randomUUID().toUpperCase();
    expect((await call(alice, "PUT", `/v1/spaces/${alice.personalSpaceId}/items/${upper}`, { category: "history", sortAt: 1, updatedAt: 1, ciphertext: "AAAA" })).status).toBe(400);
    expect((await call(alice, "PUT", `/v1/spaces/${alice.personalSpaceId}/items/${randomUUID()}`, { category: "misc", sortAt: 1, updatedAt: 1, ciphertext: "AAAA" })).status).toBe(400);
  });

  it("accepts up to 12 blob ids", async () => {
    const alice = await signUp("alice");
    const space = alice.personalSpaceId;
    const blobIds: string[] = [];
    for (let i = 0; i < 13; i++) {
      const id = randomUUID();
      expect((await call(alice, "POST", `/v1/spaces/${space}/blobs`, { id, size: 10 })).status).toBe(200);
      blobIds.push(id);
    }
    expect((await putItem(alice, space, alice.personalKey, { blobIds })).status).toBe(400);
    const twelve = await putItem(alice, space, alice.personalKey, { blobIds: blobIds.slice(0, 12) });
    expect(twelve.status).toBe(200);
    expect((await call(alice, "GET", `/v1/spaces/${space}/changes`)).body.items[0].blobIds).toHaveLength(12);
  });

  it("refuses times more than 10 minutes ahead with clock_skew", async () => {
    const alice = await signUp("alice");
    const space = alice.personalSpaceId;
    const ahead = Date.now() + 11 * 60_000;
    for (const times of [{ updatedAt: ahead }, { sortAt: ahead }, { updatedAt: 9999 * 365 * 86_400_000 }]) {
      const res = await putItem(alice, space, alice.personalKey, times);
      expect(res.status).toBe(400);
      expect(res.body.error).toBe("clock_skew");
    }
    const slightlyAhead = await putItem(alice, space, alice.personalKey, { updatedAt: Date.now() + 5 * 60_000, sortAt: Date.now() + 5 * 60_000 });
    expect(slightlyAhead.status).toBe(200);
    const del = await call(alice, "DELETE", `/v1/spaces/${space}/items/${slightlyAhead.id}?updatedAt=${ahead}`);
    expect(del.status).toBe(400);
    expect(del.body.error).toBe("clock_skew");
    expect((await call(alice, "DELETE", `/v1/spaces/${space}/items/${slightlyAhead.id}?updatedAt=${Date.now() + 6 * 60_000}`)).status).toBe(200);
  });

  it("lets only the author or the group owner overwrite or delete a group item", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const carol = await signUp("carol");
    const group = await createGroup(alice);
    await invite(alice, group, bob);
    await invite(alice, group, carol);
    const item = await putItem(bob, group.id, group.sk, { updatedAt: 1000 });
    expect(item.status).toBe(200);

    const overwrite = await putItem(carol, group.id, group.sk, { id: item.id, updatedAt: 2000 });
    expect(overwrite.status).toBe(403);
    expect(overwrite.body.error).toBe("forbidden");
    const remove = await call(carol, "DELETE", `/v1/spaces/${group.id}/items/${item.id}?updatedAt=2000`);
    expect(remove.status).toBe(403);
    expect(remove.body.error).toBe("forbidden");
    // New items are anyone's to create.
    expect((await putItem(carol, group.id, group.sk)).status).toBe(200);

    // The author and the owner can.
    expect((await putItem(bob, group.id, group.sk, { id: item.id, updatedAt: 1500 })).status).toBe(200);
    expect((await putItem(alice, group.id, group.sk, { id: item.id, updatedAt: 1600 })).status).toBe(200);
    expect((await call(alice, "DELETE", `/v1/spaces/${group.id}/items/${item.id}?updatedAt=1800`)).status).toBe(200);
    // A tombstone isn't up for grabs either, though deleting it again is a harmless no-op.
    expect((await putItem(carol, group.id, group.sk, { id: item.id, updatedAt: 3000 })).status).toBe(403);
    expect((await call(carol, "DELETE", `/v1/spaces/${group.id}/items/${item.id}?updatedAt=3000`)).status).toBe(200);

    const own = await putItem(bob, group.id, group.sk);
    expect((await call(bob, "DELETE", `/v1/spaces/${group.id}/items/${own.id}?updatedAt=${Date.now()}`)).status).toBe(200);
  });

  it("never lets a cursor pass a write that commits later", async () => {
    const alice = await signUp("alice");
    const space = alice.personalSpaceId;
    await putItem(alice, space, alice.personalKey);
    const cursor = (await call(alice, "GET", `/v1/spaces/${space}/changes?since=0`)).body.nextSince;

    // A second instance whose item INSERT stops right after its nextval, transaction still open.
    const slowPool = new pg.Pool({ connectionString: pool.options.connectionString, max: 2 });
    let release!: () => void;
    const gate = new Promise<void>((resolve) => (release = resolve));
    let reached!: () => void;
    const paused = new Promise<void>((resolve) => (reached = resolve));
    let armed = true;
    slowPool.on("connect", (client) => {
      const query = client.query.bind(client) as (...args: unknown[]) => unknown;
      (client as unknown as { query: (...args: unknown[]) => unknown }).query = (...args: unknown[]) => {
        const result = query(...args);
        if (!armed || typeof args[0] !== "string" || !args[0].startsWith("INSERT INTO items")) return result;
        armed = false;
        return (result as Promise<unknown>).then(async (res) => {
          reached();
          await gate;
          return res;
        });
      };
    });
    const slowApp = buildApp({ pool: slowPool, storage, limits: currentLimits, keys: testKeys });
    try {
      const firstId = randomUUID();
      const first = slowApp.inject({
        method: "PUT",
        url: `/v1/spaces/${space}/items/${firstId}`,
        headers: { authorization: `Bearer ${alice.token}` },
        payload: { category: "history", sortAt: Date.now(), updatedAt: Date.now(), ciphertext: b64(randomBytes(40)), blobIds: [] },
      });
      await paused;
      // T2 starts after T1 took its seq. Without the space lock it would commit first with a higher seq.
      const second = putItem(alice, space, alice.personalKey);
      await Promise.race([second, waitForLockWait()]);
      const mid = (await call(alice, "GET", `/v1/spaces/${space}/changes?since=${cursor}`)).body;
      release();
      const [t1, t2] = await Promise.all([first, second]);
      expect(t1.statusCode).toBe(200);
      expect(t2.status).toBe(200);
      const rest = (await call(alice, "GET", `/v1/spaces/${space}/changes?since=${mid.nextSince}`)).body;
      const seen = [...mid.items, ...rest.items].map((i: { id: string }) => i.id);
      expect(seen).toContain(firstId);
      expect(seen).toContain(t2.id);
    } finally {
      release();
      await slowApp.close();
      await slowPool.end();
    }
  });
});

describe("sign-up invites", () => {
  it("needs a sign-up code or an open group invite", async () => {
    const none = await trySignUp("nobody", "pw", { signupCode: undefined });
    expect(none.res.status).toBe(403);
    expect(none.res.body.error).toBe("invite_required");
    for (const bad of ["AAAA-AAAA-AAAA-AAAA", "not a code", ""]) {
      const res = (await trySignUp("guess", "pw", { signupCode: bad })).res;
      expect(res.status, bad).toBe(403);
      expect(res.body.error).toBe("invite_invalid");
    }
    expect((await trySignUp("guess", "pw", { groupInviteId: "0".repeat(64) })).res.body.error).toBe("invite_invalid");
    expect((await pool.query("SELECT 1 FROM users")).rowCount).toBe(0);
  });

  it("consumes a sign-up code, typed sloppily, exactly once", async () => {
    const alice = await signUp("alice");
    const created = await call(alice, "POST", "/v1/signup-codes");
    const sloppy = created.body.code.toLowerCase().replace(/-/g, " ").replace(/O/gi, "0");
    const { res, user } = await trySignUp("bob", "pw", { signupCode: sloppy });
    expect(res.status).toBe(201);
    const used = await trySignUp("carol", "pw", { signupCode: created.body.code });
    expect(used.res.status).toBe(403);
    expect(used.res.body.error).toBe("invite_invalid");
    const { rows } = await pool.query("SELECT used_by FROM signup_codes WHERE id = $1", [created.body.id]);
    expect(rows[0].used_by).toBe(user.uid);
  });

  it("refuses expired codes, and a failed sign-up doesn't use the code up", async () => {
    const alice = await signUp("alice");
    const code = (await call(alice, "POST", "/v1/signup-codes")).body.code;
    expect((await trySignUp("taken", "pw", { signupCode: code, email: alice.email })).res.status).toBe(409);
    expect((await call(alice, "GET", "/v1/signup-codes")).body.codes).toHaveLength(1);
    await pool.query("UPDATE signup_codes SET expires_at = now() - interval '1 second'");
    expect((await trySignUp("late", "pw", { signupCode: code })).res.body.error).toBe("invite_invalid");
  });

  it("accepts an open group invite without consuming it, so the new account can join", async () => {
    const alice = await signUp("alice");
    const group = await createGroup(alice);
    const created = await createInvite(alice, group);
    const id = cc.inviteId(cc.parseInviteCode(created.code)!);
    const { res, user } = await trySignUp("bob", "pw", { groupInviteId: id });
    expect(res.status).toBe(201);
    const bob = { ...user, token: res.body.token };
    expect((await redeem(bob, created.code)).status).toBe(201);
    // Joined, so the invite is gone and can't let anyone else in.
    expect((await trySignUp("carol", "pw", { groupInviteId: id })).res.body.error).toBe("invite_invalid");
    await createInvite(alice, group);
    await pool.query("UPDATE invites SET expires_at = now() - interval '1 second'");
    const expired = (await pool.query<{ id: string }>("SELECT id FROM invites")).rows[0]!.id;
    expect((await trySignUp("dave", "pw", { groupInviteId: expired })).res.body.error).toBe("invite_invalid");
  });
});

describe("sign-up codes", () => {
  it("creates, lists and revokes codes, storing only a hash", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const created = await call(alice, "POST", "/v1/signup-codes");
    expect(created.status).toBe(201);
    expect(created.body.code).toMatch(/^[A-Z2-7]{4}(-[A-Z2-7]{4}){3}$/);
    expect(created.body.expiresAt).toBeGreaterThan(Date.now() + 13.9 * 86_400_000);
    expect(created.body.expiresAt).toBeLessThan(Date.now() + 14.1 * 86_400_000);
    const stored = await pool.query("SELECT * FROM signup_codes WHERE id = $1", [created.body.id]);
    expect(JSON.stringify(stored.rows)).not.toContain(created.body.code.replace(/-/g, ""));

    const listed = (await call(alice, "GET", "/v1/signup-codes")).body.codes;
    expect(listed).toEqual([{ id: created.body.id, createdAt: expect.any(Number), expiresAt: created.body.expiresAt }]);
    expect((await call(bob, "GET", "/v1/signup-codes")).body.codes).toEqual([]);

    expect((await call(bob, "DELETE", `/v1/signup-codes/${created.body.id}`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/signup-codes/${created.body.id}`)).status).toBe(204);
    expect((await call(alice, "DELETE", `/v1/signup-codes/${created.body.id}`)).status).toBe(404);
    expect((await call(alice, "GET", "/v1/signup-codes")).body.codes).toEqual([]);
    expect((await trySignUp("late", "pw", { signupCode: created.body.code })).res.body.error).toBe("invite_invalid");
  });

  it("allows at most 10 open codes per user", async () => {
    const alice = await signUp("alice");
    const codes: string[] = [];
    for (let i = 0; i < 10; i++) {
      const res = await call(alice, "POST", "/v1/signup-codes");
      expect(res.status).toBe(201);
      codes.push(res.body.code);
    }
    const eleventh = await call(alice, "POST", "/v1/signup-codes");
    expect(eleventh.status).toBe(429);
    expect(eleventh.body.error).toBe("too_many_codes");
    // A used code no longer counts, and neither does an expired one.
    expect((await trySignUp("bob", "pw", { signupCode: codes[0] })).res.status).toBe(201);
    expect((await call(alice, "GET", "/v1/signup-codes")).body.codes).toHaveLength(9);
    expect((await call(alice, "POST", "/v1/signup-codes")).status).toBe(201);
    await pool.query(
      "UPDATE signup_codes SET expires_at = now() - interval '1 second' WHERE id = (SELECT id FROM signup_codes WHERE created_by = $1 AND used_at IS NULL LIMIT 1)",
      [alice.uid],
    );
    expect((await call(alice, "POST", "/v1/signup-codes")).status).toBe(201);
    expect((await call(alice, "POST", "/v1/signup-codes")).status).toBe(429);
  });
});

describe("sessions", () => {
  it("lists devices and revokes others or the current one", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const second = await logIn(alice.email, alice.password);
    await call(second.body.token, "GET", "/v1/account");
    const listed = (await call(alice, "GET", "/v1/sessions")).body.sessions;
    expect(listed).toHaveLength(2);
    for (const s of listed) {
      expect(Object.keys(s).sort()).toEqual(["city", "country", "createdAt", "current", "deviceName", "expiresAt", "id", "kind", "lastUsedAt", "platform", "windowMs"]);
      expect(s.id).toMatch(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/);
    }
    const mine = listed.find((s: { current: boolean }) => s.current);
    const other = listed.find((s: { current: boolean }) => !s.current);
    expect(mine.deviceName).toBe("test");
    expect(other.deviceName).toBeNull();

    // Someone else's session id is unknown to you.
    expect((await call(bob, "DELETE", `/v1/sessions/${other.id}`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/sessions/${randomUUID()}`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/sessions/${other.id}`)).status).toBe(204);
    expect((await call(second.body.token, "GET", "/v1/account")).status).toBe(401);
    expect((await call(alice, "GET", "/v1/sessions")).body.sessions).toHaveLength(1);
    expect((await call(alice, "DELETE", `/v1/sessions/${mine.id}`)).status).toBe(204);
    expect((await call(alice, "GET", "/v1/account")).status).toBe(401);
    expect((await call(bob, "GET", "/v1/sessions")).body.sessions).toHaveLength(1);
  });
});

describe("quotas", () => {
  it("caps a group's bytes, with scope group", async () => {
    rebuild({ groupBytes: 1000 });
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const group = await createGroup(alice);
    await invite(alice, group, bob);
    const first = randomUUID();
    expect((await rawPut(bob, group.id, 600, { id: first })).status).toBe(200);
    const over = await rawPut(alice, group.id, 500);
    expect(over.status).toBe(413);
    expect(over.body).toMatchObject({ error: "quota_exceeded", scope: "group" });
    const blob = await call(alice, "POST", `/v1/spaces/${group.id}/blobs`, { id: randomUUID(), size: 500 });
    expect(blob.status).toBe(413);
    expect(blob.body.scope).toBe("group");
    // Replacing an item only counts the difference; personal spaces aren't group-limited.
    expect((await rawPut(bob, group.id, 900, { id: first })).status).toBe(200);
    expect((await rawPut(alice, alice.personalSpaceId, 1500)).status).toBe(200);
  });

  it("caps a group's live items, counting history after the trim", async () => {
    rebuild({ groupItems: 3, historyPerSpace: 2 });
    const alice = await signUp("alice");
    const group = await createGroup(alice);
    for (let i = 0; i < 2; i++) expect((await putItem(alice, group.id, group.sk, { sortAt: i + 1 })).status).toBe(200);
    const pinned = await putItem(alice, group.id, group.sk, { category: "pinned" });
    expect(pinned.status).toBe(200);
    const over = await putItem(alice, group.id, group.sk, { category: "snippet" });
    expect(over.status).toBe(413);
    expect(over.body).toMatchObject({ error: "quota_exceeded", scope: "group" });
    // History still flows: the oldest is trimmed, so the count stays at 3.
    expect((await putItem(alice, group.id, group.sk, { sortAt: 10 })).body.trimmed).toHaveLength(1);
    // Updating a live item is fine; after a deletion there's room again.
    expect((await putItem(alice, group.id, group.sk, { id: pinned.id, category: "pinned" })).status).toBe(200);
    await call(alice, "DELETE", `/v1/spaces/${group.id}/items/${pinned.id}?updatedAt=${Date.now() + 1000}`);
    expect((await putItem(alice, group.id, group.sk, { category: "snippet" })).status).toBe(200);
    for (let i = 0; i < 4; i++) expect((await putItem(alice, alice.personalSpaceId, alice.personalKey, { category: "pinned" })).status).toBe(200);
  });

  it("caps the whole server, with scope server", async () => {
    rebuild({ totalBytes: 1000 });
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    expect((await rawPut(alice, alice.personalSpaceId, 600)).status).toBe(200);
    const over = await rawPut(bob, bob.personalSpaceId, 500);
    expect(over.status).toBe(413);
    expect(over.body).toMatchObject({ error: "quota_exceeded", scope: "server" });
    const blob = await call(bob, "POST", `/v1/spaces/${bob.personalSpaceId}/blobs`, { id: randomUUID(), size: 500 });
    expect(blob.status).toBe(413);
    expect(blob.body.scope).toBe("server");
    expect((await rawPut(bob, bob.personalSpaceId, 300)).status).toBe(200);
  });
});

describe("account deletion in groups", () => {
  it("tombstones items the user wrote in other people's groups and drops their blobs", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const group = await createGroup(alice);
    await invite(alice, group, bob);
    const used = randomUUID();
    const pending = randomUUID();
    await call(bob, "POST", `/v1/spaces/${group.id}/blobs`, { id: used, size: 10 });
    await call(bob, "POST", `/v1/spaces/${group.id}/blobs`, { id: pending, size: 10 });
    const bobs = await putItem(bob, group.id, group.sk, { blobIds: [used], updatedAt: 1000 });
    const alices = await putItem(alice, group.id, group.sk);
    const before = (await call(alice, "GET", `/v1/spaces/${group.id}/changes`)).body.nextSince;

    expect((await call(bob, "DELETE", "/v1/account", { authKey: await authKeyOf(bob) })).status).toBe(204);
    expect(deletedPaths.sort()).toEqual([`${group.id}/${used}`, `${group.id}/${pending}`].sort());
    const changes = (await call(alice, "GET", `/v1/spaces/${group.id}/changes?since=${before}`)).body.items;
    expect(changes).toHaveLength(1);
    expect(changes[0]).toMatchObject({ id: bobs.id, deleted: "user", ciphertext: null, blobIds: [], authorUid: null });
    expect(changes[0].updatedAt).toBeGreaterThan(1000);
    const live = await pool.query("SELECT id FROM items WHERE space_id = $1 AND deleted IS NULL", [group.id]);
    expect(live.rows.map((r) => r.id)).toEqual([alices.id]);
    expect((await pool.query("SELECT 1 FROM blobs")).rowCount).toBe(0);
    // A stale client can't bring it back with its old version.
    expect((await putItem(alice, group.id, group.sk, { id: bobs.id, updatedAt: 1000 })).status).toBe(409);
  });
});

describe("blob upload URLs", () => {
  it("adds the create-only header on request and won't re-issue a URL for a blob in use", async () => {
    const alice = await signUp("alice");
    const space = alice.personalSpaceId;
    const plain = await call(alice, "POST", `/v1/spaces/${space}/blobs`, { id: randomUUID(), size: 10 });
    expect(plain.body.headers).not.toHaveProperty("x-goog-if-generation-match");
    const blobId = randomUUID();
    const guarded = await call(alice, "POST", `/v1/spaces/${space}/blobs`, { id: blobId, size: 10, ifGenerationMatch: true });
    expect(guarded.body.headers).toMatchObject({ "x-goog-if-generation-match": "0", "x-goog-content-length-range": "0,10" });
    // Still pending: asking again is fine.
    expect((await call(alice, "POST", `/v1/spaces/${space}/blobs`, { id: blobId, size: 10, ifGenerationMatch: true })).status).toBe(200);
    expect((await putItem(alice, space, alice.personalKey, { blobIds: [blobId] })).status).toBe(200);
    const again = await call(alice, "POST", `/v1/spaces/${space}/blobs`, { id: blobId, size: 10, ifGenerationMatch: true });
    expect(again.status).toBe(409);
    expect(again.body.error).toBe("conflict");
  });
});

describe("client IPs, auth limits and logs", () => {
  it("uses the last X-Forwarded-For hop, so a client can't spoof its IP", async () => {
    await freshAuthWindow();
    rebuild({ authPerMinutePerIp: 2 });
    for (const [i, spoof] of ["1.1.1.1", "2.2.2.2"].entries()) {
      expect((await call(null, "POST", "/v1/auth/prelogin", { email: `s${i}@example.com` }, `${spoof}, 10.0.0.7`)).status).toBe(200);
    }
    expect((await call(null, "POST", "/v1/auth/prelogin", { email: "s3@example.com" }, "3.3.3.3, 10.0.0.7")).status).toBe(429);
    expect((await call(null, "POST", "/v1/auth/prelogin", { email: "s4@example.com" }, "10.0.0.7, 10.0.0.8")).status).toBe(200);
  });

  it("trusts as many X-Forwarded-For hops as TRUST_PROXY says", async () => {
    await freshAuthWindow();
    // Two proxies that both append (Funnel -> Caddy -> Node): the client is second from the right.
    rebuild({ authPerMinutePerIp: 1 }, { trustProxyHops: 2 });
    expect((await call(null, "POST", "/v1/auth/prelogin", { email: "h1@example.com" }, "9.9.9.9, 4.4.4.4, 127.0.0.1")).status).toBe(200);
    expect((await call(null, "POST", "/v1/auth/prelogin", { email: "h2@example.com" }, "8.8.8.8, 5.5.5.5, 127.0.0.1")).status).toBe(200);
    expect((await call(null, "POST", "/v1/auth/prelogin", { email: "h3@example.com" }, "4.4.4.4, 127.0.0.1")).status).toBe(429);
    // 0: the socket peer, whatever the header says, so every injected request is one client.
    await freshAuthWindow();
    rebuild({ authPerMinutePerIp: 1 }, { trustProxyHops: 0 });
    expect((await call(null, "POST", "/v1/auth/prelogin", { email: "h4@example.com" }, "6.6.6.6")).status).toBe(200);
    expect((await call(null, "POST", "/v1/auth/prelogin", { email: "h5@example.com" }, "7.7.7.7")).status).toBe(429);
  });

  it("counts auth attempts across instances, keyed by HMAC", async () => {
    await freshAuthWindow();
    rebuild({ authPerMinutePerEmail: 2 });
    const other = buildApp({ pool, storage, limits: currentLimits, keys: testKeys });
    try {
      expect((await call(null, "POST", "/v1/auth/prelogin", { email: "x@example.com" })).status).toBe(200);
      const res = await other.inject({ method: "POST", url: "/v1/auth/prelogin", payload: { email: "x@example.com" }, headers: { "x-forwarded-for": "10.1.1.1" } });
      expect(res.statusCode).toBe(200);
      const third = await call(null, "POST", "/v1/auth/prelogin", { email: "x@example.com" }, "10.2.2.2");
      expect(third.status).toBe(429);
      expect(third.body.retryAfter).toBeGreaterThan(0);
      expect(third.body.retryAfter).toBeLessThanOrEqual(60);
    } finally {
      await other.close();
    }
    const stored = await pool.query<{ key: Buffer }>("SELECT key FROM auth_attempts");
    expect(stored.rows.length).toBeGreaterThan(0);
    expect(stored.rows.map((r) => r.key.toString("latin1")).join()).not.toMatch(/example\.com|10\.0\.0\.1/);
  });

  it("runs scrypt a few at a time and turns away the overflow", async () => {
    const alice = await signUp("alice");
    rebuild({ scryptConcurrency: 1, scryptQueue: 1 });
    const pre = await call(null, "POST", "/v1/auth/prelogin", { email: alice.email });
    const authKey = b64(cc.passwordKeys(alice.password, Buffer.from(pre.body.kdf.salt, "base64"), ITERATIONS).authKey);
    const results = await Promise.all(
      Array.from({ length: 6 }, (_, i) => call(null, "POST", "/v1/auth/login", { email: alice.email, authKey }, `10.3.0.${i}`)),
    );
    const statuses = results.map((r) => r.status);
    expect(statuses.filter((s) => s === 200).length).toBeGreaterThanOrEqual(2);
    const busy = results.filter((r) => r.status === 429);
    expect(busy.length).toBeGreaterThan(0);
    expect(busy[0]!.body.error).toBe("rate_limited");
    expect(Number(busy[0]!.headers["retry-after"])).toBeGreaterThan(0);
  });

  it("queues semaphore work in order and refuses beyond the queue", async () => {
    const gate = new Semaphore(1, 1);
    const order: number[] = [];
    let open!: () => void;
    const first = gate.run(() => new Promise<void>((resolve) => (open = resolve)).then(() => order.push(1)));
    const second = gate.run(async () => order.push(2));
    expect(first).not.toBeNull();
    expect(second).not.toBeNull();
    expect(gate.run(async () => order.push(3))).toBeNull();
    open();
    await Promise.all([first, second]);
    expect(order).toEqual([1, 2]);
    expect(await gate.run(async () => "free again")).toBe("free again");
  });

  it("keeps IPs and emails out of request logs", async () => {
    const lines: string[] = [];
    app = buildApp({ pool, storage, limits: currentLimits, keys: testKeys, logger: true, logStream: { write: (line) => lines.push(line) } });
    const alice = await signUp("alice");
    await logIn(alice.email, alice.password, "10.4.4.4");
    await call(alice, "GET", "/v1/account");
    const log = lines.join("");
    expect(log).toContain("/v1/auth/login");
    expect(log).not.toContain("10.4.4.4");
    expect(log).not.toContain("10.0.0.1");
    expect(log).not.toContain("127.0.0.1");
    expect(log).not.toContain("example.com");
  });
});

// MARK: Contacts

type Named = TestUser & { username: string };

async function person(name: string): Promise<Named> {
  return { ...(await signUp(name.toLowerCase(), undefined, { username: name })), username: name };
}

/** The requester side: look the other person up, make the space, wrap SK to both. */
async function requestContact(from: TestUser, to: string, opts: { spaceId?: string } = {}) {
  const spaceId = opts.spaceId ?? randomUUID();
  const sk = randomBytes(32);
  const found = await call(from, "GET", `/v1/users/${encodeURIComponent(to)}`);
  if (found.status !== 200) return { spaceId, sk, ...found };
  const theirPub = Buffer.from(found.body.publicKey, "base64");
  const res = await call(from, "POST", "/v1/contacts/requests", {
    username: to,
    spaceId,
    wrappedKey: b64(cc.wrapSpaceKey(sk, spaceId, from.uid, from.id.pub)),
    recipientWrappedKey: b64(cc.wrapSpaceKey(sk, spaceId, found.body.uid, theirPub)),
  });
  return { spaceId, sk, ...res };
}

/** A one-time contact code: a fresh direct space whose SK is sealed under the code. */
async function contactCode(owner: TestUser) {
  const spaceId = randomUUID();
  const sk = randomBytes(32);
  const codeBytes = randomBytes(16);
  const res = await call(owner, "POST", "/v1/contacts/invites", {
    spaceId,
    wrappedKey: b64(cc.wrapSpaceKey(sk, spaceId, owner.uid, owner.id.pub)),
    inviteId: cc.inviteId(codeBytes),
    sealedKey: b64(cc.aeadSeal(cc.inviteKey(codeBytes), sk, cc.inviteAad(spaceId))),
  });
  return { spaceId, sk, code: cc.formatInviteCode(codeBytes), inviteId: cc.inviteId(codeBytes), ...res };
}

async function contacts(user: TestUser) {
  const spaces = (await call(user, "GET", "/v1/spaces?include=direct")).body.spaces as { id: string; kind: string }[];
  return spaces.filter((s) => s.kind === "direct");
}

describe("contacts", () => {
  it("looks up users by username, case-insensitively, without their email", async () => {
    const alice = await person("alice");
    const bob = await person("Bob.K");
    await signUp("nameless");
    const found = await call(alice, "GET", "/v1/users/bob.k");
    expect(found.status).toBe(200);
    expect(found.body).toEqual({ uid: bob.uid, username: "Bob.K", name: "Bob.K", publicKey: b64(bob.id.pub) });
    expect(JSON.stringify(found.body)).not.toContain("example.com");
    expect((await call(alice, "GET", "/v1/users/nobody")).status).toBe(404);
    expect((await call(alice, "GET", "/v1/users/ALICE")).body.error).toBe("invalid");
    expect((await call(alice, "GET", "/v1/users/a")).status).toBe(400);
    expect((await call(null, "GET", "/v1/users/bob.k")).status).toBe(401);
  });

  it("shares the invite rate limit between lookups, requests and codes", async () => {
    rebuild({ invitesPerMinute: 3 });
    const alice = await person("alice");
    await person("bob");
    expect((await call(alice, "GET", "/v1/users/bob")).status).toBe(200);
    expect((await call(alice, "GET", "/v1/users/nobody")).status).toBe(404);
    expect((await call(alice, "GET", `/v1/invites/${randomBytes(32).toString("hex")}`)).status).toBe(404);
    const limited = await call(alice, "GET", "/v1/users/bob");
    expect(limited.status).toBe(429);
    expect(limited.body.retryAfter).toBeGreaterThan(0);
    const request = await call(alice, "POST", "/v1/contacts/requests", {
      username: "bob",
      spaceId: randomUUID(),
      wrappedKey: b64(randomBytes(126)),
      recipientWrappedKey: b64(randomBytes(126)),
    });
    expect(request.status).toBe(429);
  });

  it("sends a request, keeps the recipient out until they accept, then shares the space", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const req = await requestContact(alice, "BOB");
    expect(req.status).toBe(201);
    expect(req.body).toMatchObject({ spaceId: req.spaceId, uid: bob.uid, username: "bob", name: "bob" });

    const bobsView = (await call(bob, "GET", "/v1/contacts/requests")).body;
    expect(bobsView.outgoing).toEqual([]);
    expect(bobsView.incoming).toEqual([{ spaceId: req.spaceId, uid: alice.uid, username: "alice", name: "alice", createdAt: expect.any(Number) }]);
    expect((await call(alice, "GET", "/v1/contacts/requests")).body.outgoing[0]).toMatchObject({ spaceId: req.spaceId, uid: bob.uid });

    // Pending: Bob can't read anything, nobody can send, and it isn't listed as a contact.
    expect((await call(bob, "GET", `/v1/spaces/${req.spaceId}/changes?since=0`)).status).toBe(404);
    expect((await call(bob, "GET", `/v1/spaces/${req.spaceId}/blobs/${randomUUID()}`)).status).toBe(404);
    expect((await call(bob, "POST", `/v1/spaces/${req.spaceId}/blobs`, { id: randomUUID(), size: 10 })).status).toBe(404);
    expect((await putItem(bob, req.spaceId, req.sk)).status).toBe(404);
    const early = await putItem(alice, req.spaceId, req.sk);
    expect(early.status).toBe(403);
    expect((await call(alice, "POST", `/v1/spaces/${req.spaceId}/blobs`, { id: randomUUID(), size: 10 })).status).toBe(403);
    expect(await contacts(alice)).toEqual([]);
    expect(await contacts(bob)).toEqual([]);
    // Only the recipient accepts.
    expect((await call(alice, "POST", `/v1/contacts/requests/${req.spaceId}/accept`)).status).toBe(404);

    const accepted = await call(bob, "POST", `/v1/contacts/requests/${req.spaceId}/accept`);
    expect(accepted.status).toBe(201);
    expect(accepted.body).toMatchObject({ id: req.spaceId, kind: "direct", role: "member", ownerUid: alice.uid, encryptedName: null, memberCount: 2 });
    expect(accepted.body.members).toEqual([
      { uid: alice.uid, name: "alice" },
      { uid: bob.uid, name: "bob" },
    ]);
    const sk = cc.unwrapSpaceKey(Buffer.from(accepted.body.wrappedKey, "base64"), req.spaceId, { uid: bob.uid, ...bob.id });
    expect(sk.equals(req.sk)).toBe(true);
    expect((await call(bob, "GET", "/v1/contacts/requests")).body).toEqual({ incoming: [], outgoing: [] });
    expect((await call(bob, "POST", `/v1/contacts/requests/${req.spaceId}/accept`)).status).toBe(404);

    const sent = await putItem(alice, req.spaceId, req.sk, { payload: { v: 1, type: "clip", kind: "text", text: "for bob" } });
    expect(sent.status).toBe(200);
    const inbox = (await call(bob, "GET", `/v1/spaces/${req.spaceId}/changes?since=0`)).body.items;
    expect(inbox).toHaveLength(1);
    expect(inbox[0].authorUid).toBe(alice.uid);
    const plain = cc.aeadOpen(cc.itemKey(sk), Buffer.from(inbox[0].ciphertext, "base64"), cc.aad.item(req.spaceId, sent.id, "history"));
    expect(JSON.parse(plain.toString()).text).toBe("for bob");
    expect((await contacts(alice)).map((s) => s.id)).toEqual([req.spaceId]);
    expect((await contacts(bob)).map((s) => s.id)).toEqual([req.spaceId]);
  });

  it("lists direct spaces only with include=direct", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const req = await requestContact(alice, "bob");
    await call(bob, "POST", `/v1/contacts/requests/${req.spaceId}/accept`);
    await createGroup(alice);
    const plain = (await call(alice, "GET", "/v1/spaces")).body.spaces;
    expect(plain.map((s: { kind: string }) => s.kind)).toEqual(["personal", "group"]);
    const all = (await call(alice, "GET", "/v1/spaces?include=direct")).body.spaces;
    expect(all.map((s: { kind: string }) => s.kind)).toEqual(["personal", "group", "direct"]);
    expect((await call(alice, "GET", "/v1/spaces?include=other,direct")).body.spaces).toHaveLength(3);
    expect((await call(alice, "GET", "/v1/spaces?include=directs")).body.spaces).toHaveLength(2);
  });

  it("declines or cancels a request by deleting the space", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const carol = await person("carol");
    const declined = await requestContact(alice, "bob");
    expect((await call(carol, "DELETE", `/v1/contacts/requests/${declined.spaceId}`)).status).toBe(404);
    expect((await call(bob, "DELETE", `/v1/contacts/requests/${declined.spaceId}`)).status).toBe(204);
    expect((await pool.query("SELECT 1 FROM spaces WHERE id = $1", [declined.spaceId])).rowCount).toBe(0);
    expect((await call(bob, "POST", `/v1/contacts/requests/${declined.spaceId}/accept`)).status).toBe(404);

    // Declining frees the pair for a new request, either way.
    const cancelled = await requestContact(bob, "alice");
    expect(cancelled.status).toBe(201);
    expect((await call(bob, "DELETE", `/v1/contacts/requests/${cancelled.spaceId}`)).status).toBe(204);
    expect((await call(alice, "GET", "/v1/contacts/requests")).body.incoming).toEqual([]);
    expect((await requestContact(alice, "bob")).status).toBe(201);
    // Once accepted, it's no longer a request.
    const accepted = await requestContact(alice, "carol");
    await call(carol, "POST", `/v1/contacts/requests/${accepted.spaceId}/accept`);
    expect((await call(carol, "DELETE", `/v1/contacts/requests/${accepted.spaceId}`)).status).toBe(404);
  });

  it("allows one direct space per pair, in either direction", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    expect((await requestContact(alice, "alice")).status).toBe(400);
    expect((await requestContact(alice, "nobody")).status).toBe(404);
    const first = await requestContact(alice, "bob");
    expect(first.status).toBe(201);
    expect((await requestContact(alice, "bob")).status).toBe(409);
    expect((await requestContact(bob, "alice")).status).toBe(409);
    await call(bob, "POST", `/v1/contacts/requests/${first.spaceId}/accept`);
    expect((await requestContact(bob, "alice")).status).toBe(409);
    // A request with a taken space id is a conflict too, and leaves nothing behind.
    const carol = await person("carol");
    const clash = await requestContact(carol, "alice", { spaceId: first.spaceId });
    expect(clash.status).toBe(409);
    expect((await call(alice, "GET", "/v1/contacts/requests")).body.incoming).toEqual([]);
  });

  it("settles concurrent requests in both directions to one space", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    for (let round = 0; round < 3; round++) {
      const results = await Promise.all([requestContact(alice, "bob"), requestContact(bob, "alice")]);
      expect(results.map((r) => r.status).sort()).toEqual([201, 409]);
      expect((await pool.query("SELECT 1 FROM direct_pairs")).rowCount).toBe(1);
      const winner = results.find((r) => r.status === 201)!;
      const requester = winner.body.uid === bob.uid ? alice : bob;
      expect((await call(requester, "DELETE", `/v1/contacts/requests/${winner.spaceId}`)).status).toBe(204);
    }
    // The unique index holds even if the explicit check is skipped.
    await requestContact(alice, "bob");
    const [low, high] = [alice.uid, bob.uid].sort();
    const other = randomUUID();
    await pool.query("INSERT INTO spaces (id, kind, owner_uid) VALUES ($1, 'direct', $2)", [other, bob.uid]);
    await expect(pool.query("INSERT INTO direct_pairs (space_id, uid_low, uid_high) VALUES ($1, $2, $3)", [other, low, high])).rejects.toThrow(/direct_pairs_pair/);
  });

  it("adds a contact with a one-time code, refusing your own code and existing pairs", async () => {
    const alice = await person("alice");
    const bob = await signUp("bob"); // no username needed for codes
    const carol = await person("carol");
    const created = await contactCode(alice);
    expect(created.status).toBe(201);
    expect(created.body).toMatchObject({ spaceId: created.spaceId, inviteId: created.inviteId });
    expect(created.body.expiresAt).toBeGreaterThan(Date.now() + 6.9 * 86_400_000);
    expect((await call(alice, "GET", "/v1/contacts/invites")).body.invites).toEqual([
      { spaceId: created.spaceId, inviteId: created.inviteId, createdAt: expect.any(Number), expiresAt: created.body.expiresAt },
    ]);
    // Group routes don't see it; group invite listings neither.
    expect((await call(alice, "GET", `/v1/groups/${created.spaceId}/invites`)).status).toBe(404);

    const fetched = await call(bob, "GET", `/v1/invites/${created.inviteId}`);
    expect(fetched.body).toMatchObject({ spaceId: created.spaceId, kind: "direct", ownerName: "alice", encryptedName: null, memberCount: 1 });
    expect((await call(alice, "POST", `/v1/invites/${created.inviteId}/accept`, { wrappedKey: b64(randomBytes(126)) })).body.error).toBe("invalid");
    // Writes wait for the other person.
    expect((await putItem(alice, created.spaceId, created.sk)).status).toBe(403);

    const joined = await redeem(bob, created.code);
    expect(joined.status).toBe(201);
    expect(joined.body).toMatchObject({ id: created.spaceId, kind: "direct", role: "member", memberCount: 2, encryptedName: null });
    expect((await call(alice, "GET", "/v1/contacts/invites")).body.invites).toEqual([]);
    expect((await contacts(alice)).map((s) => s.id)).toEqual([created.spaceId]);
    expect((await redeem(carol, created.code)).status).toBe(404);
    expect((await putItem(bob, created.spaceId, created.sk)).status).toBe(200);

    // Already contacts: a second code between them is refused and stays unused.
    const again = await contactCode(bob);
    expect((await redeem(alice, again.code)).status).toBe(409);
    expect((await call(bob, "GET", "/v1/contacts/invites")).body.invites).toHaveLength(1);
    // A pending request counts too, and blocks a username request afterwards.
    const req = await requestContact(carol, "alice");
    const third = await contactCode(alice);
    expect((await redeem(carol, third.code)).status).toBe(409);
    expect(req.status).toBe(201);
    expect((await call(carol, "GET", "/v1/contacts/requests")).body.outgoing).toHaveLength(1);
  });

  it("keeps group invites and direct codes apart", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const group = await createGroup(alice, "Wien");
    const groupCode = await createInvite(alice, group);
    const groupView = await call(bob, "GET", `/v1/invites/${cc.inviteId(cc.parseInviteCode(groupCode.code)!)}`);
    expect(groupView.body.kind).toBe("group");
    expect(groupView.body).not.toHaveProperty("ownerName");
    expect(groupView.body.encryptedName).not.toBeNull();

    // A contact code can't be used to sign up (that needs a group invite or a sign-up code).
    const code = await contactCode(alice);
    const { res } = await trySignUp("newbie", "pw", { groupInviteId: code.inviteId });
    expect(res.body.error).toBe("invite_invalid");

    // Group-only routes answer 404 for a direct space, even to its members.
    await redeem(bob, code.code);
    const id = code.spaceId;
    expect((await call(alice, "PATCH", `/v1/groups/${id}`, { encryptedName: b64(randomBytes(40)) })).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/groups/${id}`)).status).toBe(404);
    expect((await call(alice, "GET", `/v1/groups/${id}/members`)).status).toBe(404);
    expect((await call(bob, "DELETE", `/v1/groups/${id}/members/${bob.uid}`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/groups/${id}/members/${bob.uid}`)).status).toBe(404);
    expect((await createInvite(alice, { id, sk: code.sk })).status).toBe(404);
    expect((await call(alice, "GET", `/v1/groups/${id}/invites`)).status).toBe(404);
  });

  it("revokes a code together with its empty space", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const code = await contactCode(alice);
    expect((await call(bob, "DELETE", `/v1/contacts/invites/${code.inviteId}`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/contacts/invites/${code.inviteId}`)).status).toBe(204);
    expect((await pool.query("SELECT 1 FROM spaces WHERE id = $1", [code.spaceId])).rowCount).toBe(0);
    expect((await redeem(bob, code.code)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/contacts/invites/${code.inviteId}`)).status).toBe(404);
    // A group invite isn't a contact code.
    const group = await createGroup(alice);
    const groupCode = await createInvite(alice, group);
    expect((await call(alice, "DELETE", `/v1/contacts/invites/${cc.inviteId(cc.parseInviteCode(groupCode.code)!)}`)).status).toBe(404);
  });

  it("lets either member overwrite or delete any item, with group limits and retention", async () => {
    rebuild({ historyPerSpace: 2, groupBytes: 1000 });
    const alice = await person("alice");
    const bob = await person("bob");
    const req = await requestContact(alice, "bob");
    await call(bob, "POST", `/v1/contacts/requests/${req.spaceId}/accept`);
    const blobId = randomUUID();
    expect((await call(alice, "POST", `/v1/spaces/${req.spaceId}/blobs`, { id: blobId, size: 10 })).status).toBe(200);
    const alices = await putItem(alice, req.spaceId, req.sk, { blobIds: [blobId], category: "pinned" });
    const bobs = await putItem(bob, req.spaceId, req.sk, { category: "pinned" });
    expect((await call(bob, "DELETE", `/v1/spaces/${req.spaceId}/items/${alices.id}?updatedAt=${Date.now() + 1000}`)).status).toBe(200);
    expect(deletedPaths).toEqual([`${req.spaceId}/${blobId}`]);
    expect((await putItem(alice, req.spaceId, req.sk, { id: bobs.id, category: "pinned", updatedAt: Date.now() + 1000 })).status).toBe(200);

    for (let i = 0; i < 2; i++) expect((await putItem(alice, req.spaceId, req.sk, { sortAt: i + 1 })).body.trimmed).toEqual([]);
    expect((await putItem(bob, req.spaceId, req.sk, { sortAt: 10 })).body.trimmed).toHaveLength(1);

    const over = await rawPut(alice, req.spaceId, 1200);
    expect(over.status).toBe(413);
    expect(over.body).toMatchObject({ error: "quota_exceeded", scope: "group" });
    expect((await call(bob, "POST", `/v1/spaces/${req.spaceId}/blobs`, { id: randomUUID(), size: 2000 })).body.scope).toBe("group");
  });

  it("caps a direct space's live items like a group", async () => {
    rebuild({ groupItems: 2 });
    const alice = await person("alice");
    const bob = await person("bob");
    const req = await requestContact(alice, "bob");
    await call(bob, "POST", `/v1/contacts/requests/${req.spaceId}/accept`);
    expect((await putItem(alice, req.spaceId, req.sk, { category: "pinned" })).status).toBe(200);
    expect((await putItem(bob, req.spaceId, req.sk, { category: "pinned" })).status).toBe(200);
    expect((await putItem(bob, req.spaceId, req.sk, { category: "pinned" })).body).toMatchObject({ error: "quota_exceeded", scope: "group" });
  });

  it("ends a contact for both people, items and blobs included", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const carol = await person("carol");
    const req = await requestContact(alice, "bob");
    await call(bob, "POST", `/v1/contacts/requests/${req.spaceId}/accept`);
    const blobId = randomUUID();
    await call(bob, "POST", `/v1/spaces/${req.spaceId}/blobs`, { id: blobId, size: 10 });
    await putItem(bob, req.spaceId, req.sk, { blobIds: [blobId] });
    expect((await call(carol, "DELETE", `/v1/contacts/${req.spaceId}`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/contacts/${alice.personalSpaceId}`)).status).toBe(404);
    const group = await createGroup(alice);
    expect((await call(alice, "DELETE", `/v1/contacts/${group.id}`)).status).toBe(404);

    expect((await call(bob, "DELETE", `/v1/contacts/${req.spaceId}`)).status).toBe(204);
    expect(deletedPaths).toEqual([`${req.spaceId}/${blobId}`]);
    expect(await contacts(alice)).toEqual([]);
    expect(await contacts(bob)).toEqual([]);
    expect((await call(alice, "GET", `/v1/spaces/${req.spaceId}/changes`)).status).toBe(404);
    expect((await pool.query("SELECT 1 FROM items WHERE space_id = $1", [req.spaceId])).rowCount).toBe(0);
    // They can become contacts again.
    expect((await requestContact(bob, "alice")).status).toBe(201);
  });

  it("limits contacts, pending requests and open codes", async () => {
    rebuild({ contactsPerUser: 3, pendingContactRequests: 2, contactCodesPerUser: 1 });
    const alice = await person("alice");
    await person("bob");
    const carol = await person("carol");
    const dave = await person("dave");
    expect((await requestContact(alice, "bob")).status).toBe(201);
    expect((await requestContact(alice, "carol")).status).toBe(201);
    const tooMany = await requestContact(alice, "dave");
    expect(tooMany.status).toBe(403);
    expect(tooMany.body.error).toBe("quota_exceeded");

    expect((await contactCode(alice)).status).toBe(201);
    expect((await contactCode(alice)).body.error).toBe("quota_exceeded");
    // Two requests and a code: at the contact limit, so incoming ones are refused too…
    expect((await requestContact(dave, "alice")).body.error).toBe("quota_exceeded");
    // …and so is entering someone else's code.
    const daves = await contactCode(dave);
    expect((await redeem(alice, daves.code)).body.error).toBe("quota_exceeded");
    // Accepting doesn't change the count; declining frees room.
    const outgoing = (await call(alice, "GET", "/v1/contacts/requests")).body.outgoing;
    expect(outgoing).toHaveLength(2);
    await call(carol, "DELETE", `/v1/contacts/requests/${outgoing.find((r: { uid: string }) => r.uid === carol.uid).spaceId}`);
    expect((await redeem(alice, daves.code)).status).toBe(201);
  });

  it("deletes all direct spaces with the account", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const carol = await person("carol");
    const dave = await person("dave");
    const owned = await requestContact(alice, "bob");
    await call(bob, "POST", `/v1/contacts/requests/${owned.spaceId}/accept`);
    const joined = await contactCode(carol);
    await redeem(alice, joined.code);
    const incoming = await requestContact(dave, "alice");
    const blobId = randomUUID();
    await call(carol, "POST", `/v1/spaces/${joined.spaceId}/blobs`, { id: blobId, size: 10 });
    await putItem(carol, joined.spaceId, joined.sk, { blobIds: [blobId] });
    await putItem(alice, joined.spaceId, joined.sk);

    expect((await call(alice, "DELETE", "/v1/account", { authKey: await authKeyOf(alice) })).status).toBe(204);
    for (const id of [owned.spaceId, joined.spaceId, incoming.spaceId]) {
      expect((await pool.query("SELECT 1 FROM spaces WHERE id = $1", [id])).rowCount).toBe(0);
    }
    expect(deletedPaths).toContain(`${joined.spaceId}/${blobId}`);
    expect(await contacts(bob)).toEqual([]);
    expect(await contacts(carol)).toEqual([]);
    expect((await call(dave, "GET", "/v1/contacts/requests")).body.outgoing).toEqual([]);
    expect((await pool.query("SELECT 1 FROM direct_pairs")).rowCount).toBe(0);
  });

  it("sweeps abandoned one-member direct spaces a day after their code expires", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const expired = await contactCode(alice);
    const recent = await contactCode(alice);
    const open = await contactCode(alice);
    const pending = await requestContact(alice, "bob");
    const orphan = randomUUID(); // e.g. left behind without a request or a code
    await pool.query("INSERT INTO spaces (id, kind, owner_uid) VALUES ($1, 'direct', $2)", [orphan, alice.uid]);
    await pool.query("INSERT INTO space_members (space_id, uid, role, wrapped_key) VALUES ($1, $2, 'owner', $3)", [orphan, alice.uid, randomBytes(126)]);
    const fresh = randomUUID();
    await pool.query("INSERT INTO spaces (id, kind, owner_uid) VALUES ($1, 'direct', $2)", [fresh, alice.uid]);
    const contact = await contactCode(bob);
    await redeem(alice, contact.code);
    await pool.query("UPDATE spaces SET created_at = now() - interval '9 days' WHERE kind = 'direct' AND id <> $1", [fresh]);
    await pool.query("UPDATE invites SET expires_at = now() - interval '25 hours' WHERE space_id = $1", [expired.spaceId]);
    await pool.query("UPDATE invites SET expires_at = now() - interval '1 hour' WHERE space_id = $1", [recent.spaceId]);

    rebuild(); // a fresh instance sweeps on its first GET /v1/spaces
    await call(bob, "GET", "/v1/spaces");
    const left = (await pool.query("SELECT id FROM spaces WHERE kind = 'direct'")).rows.map((r) => r.id).sort();
    expect(left).toEqual([recent.spaceId, open.spaceId, pending.spaceId, fresh, contact.spaceId].sort());
    // Not again within the interval.
    await pool.query("UPDATE invites SET expires_at = now() - interval '25 hours' WHERE space_id = $1", [recent.spaceId]);
    await call(bob, "GET", "/v1/spaces");
    expect((await pool.query("SELECT 1 FROM spaces WHERE id = $1", [recent.spaceId])).rowCount).toBe(1);
  });
});

// MARK: Authenticators

async function createAuthenticator(owner: TestUser, id = randomUUID()) {
  const sk = randomBytes(32);
  const res = await call(owner, "POST", "/v1/authenticators", { id, wrappedKey: b64(cc.wrapSpaceKey(sk, id, owner.uid, owner.id.pub)) });
  return { id, sk, ...res };
}

const otpPayload = { v: 1, type: "otp", issuer: "GitHub", account: "me@example.com", secret: "JBSWY3DPEHPK3PXP", algorithm: "SHA1", digits: 6, period: 30 };

/** Someone else in the space, put there directly: no route adds people yet, but if one ever does they must not see the seed. */
async function addRawMember(spaceId: string, user: TestUser) {
  await pool.query("INSERT INTO space_members (space_id, uid, role, wrapped_key) VALUES ($1, $2, 'member', $3)", [spaceId, user.uid, randomBytes(126)]);
}

describe("authenticators", () => {
  it("creates an owned authenticator space and stores one otp item for its owner", async () => {
    const alice = await person("alice");
    const auth = await createAuthenticator(alice);
    expect(auth.status).toBe(201);
    expect(auth.body).toMatchObject({ id: auth.id, kind: "authenticator", role: "owner", ownerUid: alice.uid, encryptedName: null, memberCount: 1 });
    expect(auth.body.members).toEqual([{ uid: alice.uid, name: "alice" }]);
    const sk = cc.unwrapSpaceKey(Buffer.from(auth.body.wrappedKey, "base64"), auth.id, { uid: alice.uid, ...alice.id });
    expect(sk.equals(auth.sk)).toBe(true);

    const put = await putItem(alice, auth.id, auth.sk, { category: "otp", payload: otpPayload });
    expect(put.status).toBe(200);
    const items = (await call(alice, "GET", `/v1/spaces/${auth.id}/changes?since=0`)).body.items;
    expect(items).toHaveLength(1);
    expect(items[0]).toMatchObject({ id: put.id, category: "otp", authorUid: alice.uid });
    const plain = cc.aeadOpen(cc.itemKey(sk), Buffer.from(items[0].ciphertext, "base64"), cc.aad.item(auth.id, put.id, "otp"));
    expect(JSON.parse(plain.toString()).secret).toBe("JBSWY3DPEHPK3PXP");
    // Renaming overwrites the same item.
    expect((await putItem(alice, auth.id, auth.sk, { id: put.id, category: "otp", payload: { ...otpPayload, issuer: "GH" } })).status).toBe(200);
    expect((await call(alice, "DELETE", `/v1/spaces/${auth.id}/items/${put.id}?updatedAt=${Date.now()}`)).status).toBe(200);
  });

  it("refuses a taken id and more than the owned limit", async () => {
    rebuild({ authenticatorsPerUser: 2 });
    const alice = await person("alice");
    const bob = await person("bob");
    const first = await createAuthenticator(alice);
    expect((await createAuthenticator(bob, first.id)).status).toBe(409);
    expect((await createAuthenticator(alice, alice.personalSpaceId)).status).toBe(409);
    expect((await createAuthenticator(alice)).status).toBe(201);
    const over = await createAuthenticator(alice);
    expect(over.status).toBe(403);
    expect(over.body.error).toBe("quota_exceeded");
    // Other people's authenticators don't count.
    expect((await createAuthenticator(bob)).status).toBe(201);
    // Deleting one frees room.
    expect((await call(alice, "DELETE", `/v1/authenticators/${first.id}`)).status).toBe(204);
    expect((await createAuthenticator(alice)).status).toBe(201);
  });

  it("holds only one live otp item, and otp items only live in authenticators", async () => {
    const alice = await person("alice");
    const auth = await createAuthenticator(alice);
    const first = await putItem(alice, auth.id, auth.sk, { category: "otp", payload: otpPayload });
    expect(first.status).toBe(200);
    const second = await putItem(alice, auth.id, auth.sk, { category: "otp", payload: otpPayload });
    expect(second.status).toBe(403);
    expect(second.body.error).toBe("quota_exceeded");
    // After deleting the first, a replacement fits.
    await call(alice, "DELETE", `/v1/spaces/${auth.id}/items/${first.id}?updatedAt=${Date.now()}`);
    expect((await putItem(alice, auth.id, auth.sk, { category: "otp", payload: otpPayload })).status).toBe(200);

    for (const category of ["history", "pinned", "snippet", "secret", "folder"]) {
      expect((await putItem(alice, auth.id, auth.sk, { category })).body.error).toBe("invalid");
    }
    expect((await putItem(alice, alice.personalSpaceId, alice.personalKey, { category: "otp", payload: otpPayload })).body.error).toBe("invalid");
    const group = await createGroup(alice);
    expect((await putItem(alice, group.id, group.sk, { category: "otp", payload: otpPayload })).body.error).toBe("invalid");
  });

  it("refuses blob uploads, even for the owner", async () => {
    const alice = await person("alice");
    const auth = await createAuthenticator(alice);
    const res = await call(alice, "POST", `/v1/spaces/${auth.id}/blobs`, { id: randomUUID(), size: 10 });
    expect(res.status).toBe(403);
    expect(res.body.error).toBe("forbidden");
  });

  it("never lets anyone but the owner read, write or delete the item", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const auth = await createAuthenticator(alice);
    const put = await putItem(alice, auth.id, auth.sk, { category: "otp", payload: otpPayload });
    // Outsiders don't learn the space exists.
    expect((await call(bob, "GET", `/v1/spaces/${auth.id}/changes?since=0`)).status).toBe(404);
    expect((await putItem(bob, auth.id, auth.sk, { category: "otp", payload: otpPayload })).status).toBe(404);
    // Even someone in the space (no route puts them there today) is refused everything.
    await addRawMember(auth.id, bob);
    expect((await call(bob, "GET", `/v1/spaces/${auth.id}/changes?since=0`)).status).toBe(403);
    expect((await call(bob, "GET", `/v1/spaces/${auth.id}/blobs/${randomUUID()}`)).status).toBe(403);
    expect((await putItem(bob, auth.id, auth.sk, { id: put.id, category: "otp", payload: otpPayload })).status).toBe(403);
    expect((await putItem(bob, auth.id, auth.sk, { category: "otp", payload: otpPayload })).status).toBe(403);
    expect((await call(bob, "DELETE", `/v1/spaces/${auth.id}/items/${put.id}?updatedAt=${Date.now()}`)).status).toBe(403);
    expect((await call(bob, "DELETE", `/v1/authenticators/${auth.id}`)).status).toBe(403);
    expect((await call(alice, "GET", `/v1/spaces/${auth.id}/changes?since=0`)).body.items[0].deleted).toBeNull();
  });

  it("lists authenticators only when asked, with include as a comma list", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const req = await requestContact(alice, "bob");
    await call(bob, "POST", `/v1/contacts/requests/${req.spaceId}/accept`);
    await createGroup(alice);
    const auth = await createAuthenticator(alice);
    const kinds = async (q: string) => (await call(alice, "GET", `/v1/spaces${q}`)).body.spaces.map((s: { kind: string }) => s.kind);
    expect(await kinds("")).toEqual(["personal", "group"]);
    expect(await kinds("?include=direct")).toEqual(["personal", "group", "direct"]);
    expect(await kinds("?include=authenticator")).toEqual(["personal", "group", "authenticator"]);
    expect(await kinds("?include=direct,authenticator")).toEqual(["personal", "group", "direct", "authenticator"]);
    expect(await kinds("?include=authenticators")).toEqual(["personal", "group"]);
    const listed = (await call(alice, "GET", "/v1/spaces?include=authenticator")).body.spaces.find((s: { id: string }) => s.id === auth.id);
    expect(listed).toMatchObject({ role: "owner", ownerUid: alice.uid, encryptedName: null });
  });

  it("deletes for the owner only, with its item; 404 for other kinds and strangers", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const auth = await createAuthenticator(alice);
    await putItem(alice, auth.id, auth.sk, { category: "otp", payload: otpPayload });
    expect((await call(bob, "DELETE", `/v1/authenticators/${auth.id}`)).status).toBe(404);
    const group = await createGroup(alice);
    expect((await call(alice, "DELETE", `/v1/authenticators/${group.id}`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/authenticators/${alice.personalSpaceId}`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/authenticators/${auth.id}`)).status).toBe(204);
    expect((await pool.query("SELECT 1 FROM items WHERE space_id = $1", [auth.id])).rowCount).toBe(0);
    expect((await call(alice, "GET", `/v1/spaces/${auth.id}/changes?since=0`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/authenticators/${auth.id}`)).status).toBe(404);
  });

  it("answers group-only and contact routes with 404 for authenticators", async () => {
    const alice = await person("alice");
    const auth = await createAuthenticator(alice);
    const name = b64(randomBytes(40));
    expect((await call(alice, "PATCH", `/v1/groups/${auth.id}`, { encryptedName: name })).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/groups/${auth.id}`)).status).toBe(404);
    expect((await call(alice, "GET", `/v1/groups/${auth.id}/members`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/groups/${auth.id}/members/${alice.uid}`)).status).toBe(404);
    expect((await createInvite(alice, { id: auth.id, sk: auth.sk })).status).toBe(404);
    expect((await call(alice, "GET", `/v1/groups/${auth.id}/invites`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/contacts/${auth.id}`)).status).toBe(404);
    expect((await pool.query("SELECT 1 FROM spaces WHERE id = $1", [auth.id])).rowCount).toBe(1);
  });

  it("looks up users by uid only for contacts and group co-members", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const carol = await person("carol");
    const dave = await person("dave");
    const erin = await person("erin");
    await befriend(alice, bob);
    const group = await createGroup(alice);
    expect((await invite(alice, group, carol)).status).toBe(201);
    expect((await requestContact(alice, "dave")).status).toBe(201); // pending: not a relationship yet

    const found = await call(alice, "GET", `/v1/users/id/${bob.uid}`);
    expect(found.status).toBe(200);
    expect(found.body).toEqual({ uid: bob.uid, username: "bob", name: "bob", publicKey: b64(bob.id.pub) });
    expect((await call(carol, "GET", `/v1/users/id/${alice.uid}`)).body.uid).toBe(alice.uid);
    expect((await call(alice, "GET", `/v1/users/id/${dave.uid}`)).status).toBe(404);
    expect((await call(alice, "GET", `/v1/users/id/${erin.uid}`)).status).toBe(404);
    expect((await call(alice, "GET", `/v1/users/id/${alice.uid}`)).status).toBe(404);
    expect((await call(alice, "GET", `/v1/users/id/${randomUUID()}`)).status).toBe(404);
    // Group co-members, not group-of-a-group: bob and carol don't know each other.
    expect((await call(bob, "GET", `/v1/users/id/${carol.uid}`)).status).toBe(404);
    // Leaving the group ends it.
    await call(carol, "DELETE", `/v1/groups/${group.id}/members/${carol.uid}`);
    expect((await call(carol, "GET", `/v1/users/id/${alice.uid}`)).status).toBe(404);
  });

  it("shares the invite rate limit for uid lookups", async () => {
    rebuild({ invitesPerMinute: 2 });
    const alice = await person("alice");
    const bob = await person("bob");
    await befriend(alice, bob);
    rebuild({ invitesPerMinute: 2 }); // befriend used the lookup budget
    expect((await call(alice, "GET", `/v1/users/id/${bob.uid}`)).status).toBe(200);
    expect((await call(alice, "GET", "/v1/users/bob")).status).toBe(200);
    expect((await call(alice, "GET", `/v1/users/id/${bob.uid}`)).status).toBe(429);
  });

  it("shares codes, never the seed, only with people the owner knows", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const carol = await person("carol");
    await befriend(alice, bob);
    const auth = await createAuthenticator(alice);
    await putItem(alice, auth.id, auth.sk, { category: "otp", payload: otpPayload });

    expect((await shareCodes(alice, auth.id, carol)).status).toBe(403);
    expect((await shareCodes(alice, auth.id, carol)).body.error).toBe("forbidden");
    expect((await shareCodes(alice, auth.id, alice)).status).toBe(400);
    const batch = randomBytes(2000);
    const until = Date.now() + 24 * 3600_000;
    const shared = await shareCodes(alice, auth.id, bob, { sealedCodes: batch, codesUntil: until });
    expect(shared.status).toBe(200);

    // Bob gets the batch, not the space: no membership, no item, nothing in his space list.
    const codes = (await call(bob, "GET", "/v1/shared-codes")).body.shared;
    expect(codes).toEqual([{ spaceId: auth.id, ownerUid: alice.uid, ownerName: "alice", codesUntil: until, sealedCodes: b64(batch), updatedAt: expect.any(Number) }]);
    expect((await call(bob, "GET", `/v1/spaces/${auth.id}/changes?since=0`)).status).toBe(404);
    expect((await call(bob, "GET", "/v1/spaces?include=direct,authenticator")).body.spaces.map((s: { id: string }) => s.id)).not.toContain(auth.id);
    expect((await call(bob, "GET", `/v1/authenticators/${auth.id}/shares`)).status).toBe(404);
    expect((await call(alice, "GET", "/v1/shared-codes")).body.shared).toEqual([]);
    expect((await pool.query("SELECT uid FROM space_members WHERE space_id = $1", [auth.id])).rows).toEqual([{ uid: alice.uid }]);

    const listed = (await call(alice, "GET", `/v1/authenticators/${auth.id}/shares`)).body.shares;
    expect(listed).toEqual([{ uid: bob.uid, username: "bob", name: "bob", codesUntil: until, createdAt: expect.any(Number) }]);

    // A top-up replaces the batch; only the owner can upload.
    const next = randomBytes(3000);
    expect((await shareCodes(alice, auth.id, bob, { sealedCodes: next, codesUntil: until + 1000 })).status).toBe(200);
    const after = (await call(bob, "GET", "/v1/shared-codes")).body.shared;
    expect(after).toHaveLength(1);
    expect(after[0]).toMatchObject({ sealedCodes: b64(next), codesUntil: until + 1000 });
    expect(after[0].updatedAt).toBeGreaterThanOrEqual(codes[0].updatedAt);
    expect((await shareCodes(bob, auth.id, bob)).status).toBe(404);
    expect((await shareCodes(carol, auth.id, bob)).status).toBe(404);
    // Shares exist only on authenticators.
    const group = await createGroup(alice);
    expect((await shareCodes(alice, group.id, bob)).status).toBe(404);
  });

  it("validates batches: at most 128 KiB and 25 hours ahead", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    await befriend(alice, bob);
    const auth = await createAuthenticator(alice);
    expect((await shareCodes(alice, auth.id, bob, { sealedCodes: randomBytes(128 * 1024) })).status).toBe(200);
    expect((await shareCodes(alice, auth.id, bob, { sealedCodes: randomBytes(128 * 1024 + 1) })).body.error).toBe("invalid");
    expect((await shareCodes(alice, auth.id, bob, { codesUntil: Date.now() + 24.9 * 3600_000 })).status).toBe(200);
    expect((await shareCodes(alice, auth.id, bob, { codesUntil: Date.now() + 25.1 * 3600_000 })).body.error).toBe("invalid");
    const empty = await call(alice, "PUT", `/v1/authenticators/${auth.id}/shares/${bob.uid}`, { codesUntil: Date.now(), sealedCodes: "" });
    expect(empty.status).toBe(400);
  });

  it("limits shares per authenticator and authenticators shared with a user", async () => {
    rebuild({ sharesPerAuthenticator: 2, sharedAuthenticatorsPerUser: 2 });
    const alice = await person("alice");
    const people = [await person("bob"), await person("carol"), await person("dave")];
    const group = await createGroup(alice);
    for (const p of people) expect((await invite(alice, group, p)).status).toBe(201);
    const auth = await createAuthenticator(alice);
    expect((await shareCodes(alice, auth.id, people[0]!)).status).toBe(200);
    expect((await shareCodes(alice, auth.id, people[1]!)).status).toBe(200);
    const over = await shareCodes(alice, auth.id, people[2]!);
    expect(over.status).toBe(403);
    expect(over.body.error).toBe("quota_exceeded");
    // Topping up an existing share isn't a new one.
    expect((await shareCodes(alice, auth.id, people[1]!)).status).toBe(200);

    const second = await createAuthenticator(alice);
    const third = await createAuthenticator(alice);
    expect((await shareCodes(alice, second.id, people[0]!)).status).toBe(200);
    const full = await shareCodes(alice, third.id, people[0]!);
    expect(full.status).toBe(403);
    expect(full.body.error).toBe("quota_exceeded");
    // Leaving frees room.
    expect((await call(people[0]!, "DELETE", `/v1/authenticators/${auth.id}/shares/${people[0]!.uid}`)).status).toBe(204);
    expect((await shareCodes(alice, third.id, people[0]!)).status).toBe(200);
  });

  it("removes a share by the owner or the recipient leaving, deleting the batch at once", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const carol = await person("carol");
    const group = await createGroup(alice);
    await invite(alice, group, bob);
    await invite(alice, group, carol);
    const auth = await createAuthenticator(alice);
    await shareCodes(alice, auth.id, bob);
    await shareCodes(alice, auth.id, carol);

    // Neither another recipient nor a stranger can remove someone.
    expect((await call(carol, "DELETE", `/v1/authenticators/${auth.id}/shares/${bob.uid}`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/authenticators/${auth.id}/shares/${alice.uid}`)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/authenticators/${group.id}/shares/${bob.uid}`)).status).toBe(404);

    expect((await call(alice, "DELETE", `/v1/authenticators/${auth.id}/shares/${bob.uid}`)).status).toBe(204);
    expect((await call(bob, "GET", "/v1/shared-codes")).body.shared).toEqual([]);
    expect((await pool.query("SELECT 1 FROM authenticator_shares WHERE recipient_uid = $1", [bob.uid])).rowCount).toBe(0);
    expect((await call(alice, "DELETE", `/v1/authenticators/${auth.id}/shares/${bob.uid}`)).status).toBe(404);

    expect((await call(carol, "DELETE", `/v1/authenticators/${auth.id}/shares/${carol.uid}`)).status).toBe(204);
    expect((await call(carol, "GET", "/v1/shared-codes")).body.shared).toEqual([]);
    expect((await call(alice, "GET", `/v1/authenticators/${auth.id}/shares`)).body.shares).toEqual([]);
  });

  it("transfers ownership to someone it's shared with, swapping who holds the seed", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    const carol = await person("carol");
    const group = await createGroup(alice);
    await invite(alice, group, bob);
    await invite(alice, group, carol);
    const auth = await createAuthenticator(alice);
    const item = await putItem(alice, auth.id, auth.sk, { category: "otp", payload: otpPayload });
    await shareCodes(alice, auth.id, carol);
    const wrapFor = (u: TestUser) => b64(cc.wrapSpaceKey(auth.sk, auth.id, u.uid, u.id.pub));

    // Only to someone with a share, and only by the owner.
    expect((await call(alice, "POST", `/v1/authenticators/${auth.id}/transfer`, { uid: bob.uid, wrappedKey: wrapFor(bob) })).status).toBe(400);
    expect((await call(alice, "POST", `/v1/authenticators/${auth.id}/transfer`, { uid: alice.uid, wrappedKey: wrapFor(alice) })).status).toBe(400);
    await shareCodes(alice, auth.id, bob);
    expect((await call(bob, "POST", `/v1/authenticators/${auth.id}/transfer`, { uid: bob.uid, wrappedKey: wrapFor(bob) })).status).toBe(404);
    expect((await call(alice, "POST", `/v1/authenticators/${group.id}/transfer`, { uid: bob.uid, wrappedKey: wrapFor(bob) })).status).toBe(404);

    expect((await call(alice, "POST", `/v1/authenticators/${auth.id}/transfer`, { uid: bob.uid, wrappedKey: wrapFor(bob) })).status).toBe(204);

    // Bob is now the only member and owner, and can read and write the item.
    expect((await pool.query("SELECT uid, role FROM space_members WHERE space_id = $1", [auth.id])).rows).toEqual([{ uid: bob.uid, role: "owner" }]);
    const bobsSpace = (await call(bob, "GET", "/v1/spaces?include=authenticator")).body.spaces.find((s: { id: string }) => s.id === auth.id);
    expect(bobsSpace).toMatchObject({ kind: "authenticator", role: "owner", ownerUid: bob.uid, memberCount: 1 });
    expect(cc.unwrapSpaceKey(Buffer.from(bobsSpace.wrappedKey, "base64"), auth.id, { uid: bob.uid, ...bob.id }).equals(auth.sk)).toBe(true);
    const items = (await call(bob, "GET", `/v1/spaces/${auth.id}/changes?since=0`)).body.items;
    expect(items.map((i: { id: string; authorUid: string }) => [i.id, i.authorUid])).toEqual([[item.id, bob.uid]]);
    expect((await putItem(bob, auth.id, auth.sk, { id: item.id, category: "otp", payload: otpPayload })).status).toBe(200);

    // Alice lost the seed: she can't read, write, share or delete, and it's gone from her space list.
    expect((await call(alice, "GET", `/v1/spaces/${auth.id}/changes?since=0`)).status).toBe(404);
    expect((await putItem(alice, auth.id, auth.sk, { id: item.id, category: "otp", payload: otpPayload })).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/spaces/${auth.id}/items/${item.id}?updatedAt=${Date.now()}`)).status).toBe(404);
    expect((await shareCodes(alice, auth.id, carol)).status).toBe(404);
    expect((await call(alice, "DELETE", `/v1/authenticators/${auth.id}`)).status).toBe(404);
    expect((await call(alice, "GET", "/v1/spaces?include=authenticator")).body.spaces.map((s: { id: string }) => s.id)).not.toContain(auth.id);
    // …and gets an empty share instead; Bob's share is gone; Carol's stays.
    expect((await call(alice, "GET", "/v1/shared-codes")).body.shared).toEqual([
      { spaceId: auth.id, ownerUid: bob.uid, ownerName: "bob", codesUntil: null, sealedCodes: null, updatedAt: expect.any(Number) },
    ]);
    expect((await call(bob, "GET", "/v1/shared-codes")).body.shared).toEqual([]);
    const shares = (await call(bob, "GET", `/v1/authenticators/${auth.id}/shares`)).body.shares;
    expect(shares.map((s: { uid: string }) => s.uid).sort()).toEqual([alice.uid, carol.uid].sort());
    expect(shares.find((s: { uid: string }) => s.uid === alice.uid).codesUntil).toBeNull();
    // The new owner tops Alice up, or removes her.
    expect((await shareCodes(bob, auth.id, alice)).status).toBe(200);
    expect((await call(bob, "DELETE", `/v1/authenticators/${auth.id}/shares/${alice.uid}`)).status).toBe(204);
  });

  it("checks the new owner's limit on transfer", async () => {
    rebuild({ authenticatorsPerUser: 1 });
    const alice = await person("alice");
    const bob = await person("bob");
    await befriend(alice, bob);
    const auth = await createAuthenticator(alice);
    await createAuthenticator(bob);
    await shareCodes(alice, auth.id, bob);
    const res = await call(alice, "POST", `/v1/authenticators/${auth.id}/transfer`, {
      uid: bob.uid,
      wrappedKey: b64(cc.wrapSpaceKey(auth.sk, auth.id, bob.uid, bob.id.pub)),
    });
    expect(res.status).toBe(403);
    expect(res.body.error).toBe("quota_exceeded");
    // Nothing changed.
    expect((await pool.query("SELECT owner_uid FROM spaces WHERE id = $1", [auth.id])).rows[0].owner_uid).toBe(alice.uid);
    expect((await call(bob, "GET", "/v1/shared-codes")).body.shared).toHaveLength(1);
  });

  it("deletes shares with the authenticator", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    await befriend(alice, bob);
    const auth = await createAuthenticator(alice);
    await shareCodes(alice, auth.id, bob);
    expect((await call(alice, "DELETE", `/v1/authenticators/${auth.id}`)).status).toBe(204);
    expect((await call(bob, "GET", "/v1/shared-codes")).body.shared).toEqual([]);
  });

  it("goes with its owner's account, and shares to a deleted account go too", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    await befriend(alice, bob);
    const mine = await createAuthenticator(alice);
    await putItem(alice, mine.id, mine.sk, { category: "otp", payload: otpPayload });
    await shareCodes(alice, mine.id, bob);
    const bobs = await createAuthenticator(bob);
    await putItem(bob, bobs.id, bobs.sk, { category: "otp", payload: otpPayload });
    await shareCodes(bob, bobs.id, alice);
    expect((await call(alice, "DELETE", "/v1/account", { authKey: await authKeyOf(alice) })).status).toBe(204);
    expect((await pool.query("SELECT 1 FROM spaces WHERE id = $1", [mine.id])).rowCount).toBe(0);
    expect((await pool.query("SELECT 1 FROM items WHERE space_id = $1", [mine.id])).rowCount).toBe(0);
    expect((await call(bob, "GET", "/v1/shared-codes")).body.shared).toEqual([]);
    expect((await call(bob, "GET", `/v1/authenticators/${bobs.id}/shares`)).body.shares).toEqual([]);
    expect((await call(bob, "GET", `/v1/spaces/${bobs.id}/changes?since=0`)).body.items[0].deleted).toBeNull();
  });

  it("keeps a transferred authenticator when the old owner deletes their account", async () => {
    const alice = await person("alice");
    const bob = await person("bob");
    await befriend(alice, bob);
    const auth = await createAuthenticator(alice);
    await putItem(alice, auth.id, auth.sk, { category: "otp", payload: otpPayload });
    await shareCodes(alice, auth.id, bob);
    await call(alice, "POST", `/v1/authenticators/${auth.id}/transfer`, { uid: bob.uid, wrappedKey: b64(cc.wrapSpaceKey(auth.sk, auth.id, bob.uid, bob.id.pub)) });
    expect((await call(alice, "DELETE", "/v1/account", { authKey: await authKeyOf(alice) })).status).toBe(204);
    const items = (await call(bob, "GET", `/v1/spaces/${auth.id}/changes?since=0`)).body.items;
    expect(items).toHaveLength(1);
    expect(items[0].deleted).toBeNull();
    expect((await call(bob, "GET", `/v1/authenticators/${auth.id}/shares`)).body.shares).toEqual([]);
  });
});

describe("member access", () => {
  const setAccess = (owner: TestUser, groupId: string, uid: string, body: object) => call(owner, "PATCH", `/v1/groups/${groupId}/members/${uid}`, body);
  const groupEntry = async (user: TestUser, groupId: string) =>
    (await call(user, "GET", "/v1/spaces")).body.spaces.find((s: { id: string }) => s.id === groupId);

  it("lets only the owner change a member's access, never the owner's own", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const carol = await signUp("carol");
    const group = await createGroup(alice);
    await invite(alice, group, bob);
    await invite(alice, group, carol);

    expect(await groupEntry(bob, group.id)).toMatchObject({ canSend: true, canSeeSecrets: true });
    const changed = await setAccess(alice, group.id, bob.uid, { canSend: false });
    expect(changed.status).toBe(200);
    expect(changed.body).toEqual({ uid: bob.uid, username: null, name: bob.email.split("@")[0], role: "member", canSend: false, canSeeSecrets: true });
    expect((await setAccess(alice, group.id, bob.uid, { canSeeSecrets: false })).body).toMatchObject({ canSend: false, canSeeSecrets: false });
    expect(await groupEntry(bob, group.id)).toMatchObject({ canSend: false, canSeeSecrets: false });
    expect(await groupEntry(alice, group.id)).toMatchObject({ canSend: true, canSeeSecrets: true });
    const members = (await call(carol, "GET", `/v1/groups/${group.id}/members`)).body.members;
    expect(members.map((m: { canSend: boolean; canSeeSecrets: boolean }) => [m.canSend, m.canSeeSecrets])).toEqual([
      [true, true],
      [false, false],
      [true, true],
    ]);

    const byMember = await setAccess(carol, group.id, bob.uid, { canSend: true });
    expect(byMember.status).toBe(403);
    expect(byMember.body.error).toBe("forbidden");
    expect((await setAccess(bob, group.id, bob.uid, { canSend: true })).status).toBe(403);
    expect((await setAccess(alice, group.id, alice.uid, { canSend: false })).status).toBe(400);
    expect((await setAccess(alice, group.id, bob.uid, {})).status).toBe(400);
    expect((await setAccess(alice, group.id, bob.uid, { canSend: "no" })).status).toBe(400);
    expect((await setAccess(alice, group.id, randomUUID(), { canSend: false })).status).toBe(404);
    const outsider = await signUp("dave");
    expect((await setAccess(outsider, group.id, bob.uid, { canSend: true })).status).toBe(404);
    // Personal spaces aren't groups.
    expect((await setAccess(alice, alice.personalSpaceId, alice.uid, { canSend: false })).status).toBe(404);
    // Only groups carry the flags in the spaces list.
    expect(await groupEntry(alice, alice.personalSpaceId)).not.toHaveProperty("canSend");
  });

  it("without Send refuses new items, changes and blob uploads, but still allows deleting your own items", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const group = await createGroup(alice);
    await invite(alice, group, bob);
    const own = await putItem(bob, group.id, group.sk, { category: "pinned" });
    expect(own.status).toBe(200);
    const theirs = await putItem(alice, group.id, group.sk, { category: "pinned" });
    await setAccess(alice, group.id, bob.uid, { canSend: false });

    const fresh = await putItem(bob, group.id, group.sk);
    expect(fresh.status).toBe(403);
    expect(fresh.body.error).toBe("send_not_allowed");
    const change = await putItem(bob, group.id, group.sk, { id: own.id, category: "pinned" });
    expect(change.status).toBe(403);
    expect(change.body.error).toBe("send_not_allowed");
    const blob = await call(bob, "POST", `/v1/spaces/${group.id}/blobs`, { id: randomUUID(), size: 10 });
    expect(blob.status).toBe(403);
    expect(blob.body.error).toBe("send_not_allowed");

    // Reading still works, and the existing author/owner rule decides deletes.
    expect((await call(bob, "GET", `/v1/spaces/${group.id}/changes?since=0`)).body.items).toHaveLength(2);
    expect((await call(bob, "DELETE", `/v1/spaces/${group.id}/items/${theirs.id}?updatedAt=${Date.now()}`)).status).toBe(403);
    expect((await call(bob, "DELETE", `/v1/spaces/${group.id}/items/${own.id}?updatedAt=${Date.now()}`)).status).toBe(200);

    await setAccess(alice, group.id, bob.uid, { canSend: true });
    expect((await putItem(bob, group.id, group.sk)).status).toBe(200);
  });

  it("without Secrets hides secrets and their tombstones and refuses to touch them", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const group = await createGroup(alice);
    await invite(alice, group, bob);
    const plain = await putItem(alice, group.id, group.sk, { category: "pinned" });
    const secret = await putItem(alice, group.id, group.sk, { category: "secret" });
    const gone = await putItem(bob, group.id, group.sk, { category: "secret" });
    expect((await call(bob, "DELETE", `/v1/spaces/${group.id}/items/${gone.id}?updatedAt=${Date.now()}`)).status).toBe(200);
    await setAccess(alice, group.id, bob.uid, { canSeeSecrets: false });

    const feed = (await call(bob, "GET", `/v1/spaces/${group.id}/changes?since=0`)).body;
    expect(feed.items.map((i: { id: string }) => i.id)).toEqual([plain.id]);
    expect(feed.hasMore).toBe(false);
    // Paging past filtered rows still works.
    const paged = (await call(bob, "GET", `/v1/spaces/${group.id}/changes?since=0&limit=1`)).body;
    expect(paged.items.map((i: { id: string }) => i.id)).toEqual([plain.id]);
    expect((await call(bob, "GET", `/v1/spaces/${group.id}/changes?since=${paged.nextSince}`)).body.items).toEqual([]);
    // The owner still sees all three.
    expect((await call(alice, "GET", `/v1/spaces/${group.id}/changes?since=0`)).body.items).toHaveLength(3);

    const create = await putItem(bob, group.id, group.sk, { category: "secret" });
    expect(create.status).toBe(403);
    expect(create.body.error).toBe("forbidden");
    // Turning someone else's item into a secret, or a secret into something else, is refused too.
    const own = await putItem(bob, group.id, group.sk, { category: "pinned" });
    expect(own.status).toBe(200);
    expect((await putItem(bob, group.id, group.sk, { id: own.id, category: "secret" })).body.error).toBe("forbidden");
    expect((await putItem(bob, group.id, group.sk, { id: gone.id, category: "pinned" })).body.error).toBe("forbidden");
    const del = await call(bob, "DELETE", `/v1/spaces/${group.id}/items/${gone.id}?updatedAt=${Date.now()}`);
    expect(del.status).toBe(403);
    expect(del.body.error).toBe("forbidden");
    expect((await call(bob, "DELETE", `/v1/spaces/${group.id}/items/${secret.id}?updatedAt=${Date.now()}`)).status).toBe(403);

    // Without Send as well, a secret write reports send_not_allowed first.
    await setAccess(alice, group.id, bob.uid, { canSend: false });
    expect((await putItem(bob, group.id, group.sk, { category: "secret" })).body.error).toBe("send_not_allowed");

    await setAccess(alice, group.id, bob.uid, { canSeeSecrets: true });
    expect((await call(bob, "GET", `/v1/spaces/${group.id}/changes?since=0`)).body.items).toHaveLength(4);
  });

  it("leaves personal spaces alone even if their row says otherwise", async () => {
    const alice = await signUp("alice");
    await pool.query("UPDATE space_members SET can_send = false, can_see_secrets = false WHERE uid = $1", [alice.uid]);
    const secret = await putItem(alice, alice.personalSpaceId, alice.personalKey, { category: "secret" });
    expect(secret.status).toBe(200);
    expect((await call(alice, "POST", `/v1/spaces/${alice.personalSpaceId}/blobs`, { id: randomUUID(), size: 10 })).status).toBe(200);
    expect((await call(alice, "GET", `/v1/spaces/${alice.personalSpaceId}/changes?since=0`)).body.items).toHaveLength(1);
    expect((await call(alice, "DELETE", `/v1/spaces/${alice.personalSpaceId}/items/${secret.id}?updatedAt=${Date.now()}`)).status).toBe(200);
  });
});

/** Makes `to` a contact of `from` (request + accept). */
async function befriend(from: Named, to: Named) {
  const req = await requestContact(from, to.username);
  expect(req.status).toBe(201);
  expect((await call(to, "POST", `/v1/contacts/requests/${req.spaceId}/accept`)).status).toBe(201);
  return req;
}

/** The owner uploads a batch for someone (random bytes: the server never opens it). */
function shareCodes(owner: TestUser, spaceId: string, to: TestUser, opts: { sealedCodes?: Buffer; codesUntil?: number } = {}) {
  return call(owner, "PUT", `/v1/authenticators/${spaceId}/shares/${to.uid}`, {
    codesUntil: opts.codesUntil ?? Date.now() + 24 * 3600_000,
    sealedCodes: b64(opts.sealedCodes ?? randomBytes(1000)),
  });
}

describe("heads", () => {
  type Heads = { heads: Record<string, number>; spaces: string; codes: string; contacts: string; rev: string };
  const heads = async (user: TestUser): Promise<Heads> => {
    const res = await call(user, "GET", "/v1/heads");
    expect(res.status).toBe(200);
    return res.body;
  };

  it("moves a space's head with every write, and nothing else", async () => {
    const alice = await signUp("alice");
    const start = await heads(alice);
    expect(start.heads).toEqual({ [alice.personalSpaceId]: 0 });
    expect(await heads(alice)).toEqual(start);

    const put = await putItem(alice, alice.personalSpaceId, alice.personalKey);
    expect(put.status).toBe(200);
    const after = await heads(alice);
    const seq = (await call(alice, "GET", `/v1/spaces/${alice.personalSpaceId}/changes?since=0`)).body.nextSince;
    expect(after.heads[alice.personalSpaceId]).toBe(seq);
    expect({ ...after, heads: start.heads, rev: start.rev }).toEqual(start);
    expect(after.rev).not.toBe(start.rev);

    expect((await call(alice, "DELETE", `/v1/spaces/${alice.personalSpaceId}/items/${put.id}?updatedAt=${Date.now()}`)).status).toBe(200);
    expect((await heads(alice)).heads[alice.personalSpaceId]).toBeGreaterThan(seq);
  });

  it("changes the spaces revision for membership, names, members' names and access", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const group = await createGroup(alice);
    const a0 = await heads(alice);
    expect(Object.keys(a0.heads).sort()).toEqual([alice.personalSpaceId, group.id].sort());

    await invite(alice, group, bob);
    expect((await heads(alice)).spaces).not.toBe(a0.spaces);
    const b1 = await heads(bob);
    expect(b1.heads).toHaveProperty(group.id);

    const renamed = await call(alice, "PATCH", `/v1/groups/${group.id}`, {
      encryptedName: b64(cc.aeadSeal(cc.nameKey(group.sk), Buffer.from("Renamed"), cc.aad.name(group.id))),
    });
    expect(renamed.status).toBe(204);
    const b2 = await heads(bob);
    expect(b2.spaces).not.toBe(b1.spaces);

    expect((await call(alice, "PUT", "/v1/account/username", { username: "alicia" })).status).toBe(200);
    const b3 = await heads(bob);
    expect(b3.spaces).not.toBe(b2.spaces);

    expect((await call(alice, "PATCH", `/v1/groups/${group.id}/members/${bob.uid}`, { canSend: false })).status).toBe(200);
    const b4 = await heads(bob);
    expect(b4.spaces).not.toBe(b3.spaces);
    expect(b4.heads).toEqual(b3.heads);

    expect((await call(alice, "DELETE", `/v1/groups/${group.id}/members/${bob.uid}`)).status).toBe(204);
    const b5 = await heads(bob);
    expect(b5.heads).not.toHaveProperty(group.id);
    expect(b5.spaces).not.toBe(b4.spaces);
  });

  it("doesn't move the head for secrets a member can't see", async () => {
    const alice = await signUp("alice");
    const bob = await signUp("bob");
    const group = await createGroup(alice);
    await invite(alice, group, bob);
    expect((await call(alice, "PATCH", `/v1/groups/${group.id}/members/${bob.uid}`, { canSeeSecrets: false })).status).toBe(200);
    expect((await putItem(alice, group.id, group.sk)).status).toBe(200);
    const before = await heads(bob);
    const aliceBefore = await heads(alice);
    expect((await putItem(alice, group.id, group.sk, { category: "secret" })).status).toBe(200);
    expect((await heads(bob)).heads[group.id]).toBe(before.heads[group.id]);
    expect((await heads(alice)).heads[group.id]).toBeGreaterThan(aliceBefore.heads[group.id]!);
    expect((await putItem(alice, group.id, group.sk)).status).toBe(200);
    expect((await heads(bob)).heads[group.id]).toBeGreaterThan(before.heads[group.id]!);
  });

  it("changes the contacts and codes revisions for requests, codes and shared batches", async () => {
    const alice = await person("Alice");
    const bob = await person("Bob");
    const a0 = await heads(alice);
    const b0 = await heads(bob);
    const req = await requestContact(alice, "Bob");
    expect(req.status).toBe(201);
    const b1 = await heads(bob);
    expect(b1.contacts).not.toBe(b0.contacts);
    expect((await heads(alice)).contacts).not.toBe(a0.contacts);

    expect((await call(bob, "POST", `/v1/contacts/requests/${req.spaceId}/accept`)).status).toBe(201);
    const b2 = await heads(bob);
    expect(b2.contacts).toBe(b0.contacts); // nothing pending any more…
    expect(b2.spaces).not.toBe(b1.spaces); // …but there's a contact

    const a1 = await heads(alice);
    expect((await contactCode(alice)).status).toBe(201);
    const a2 = await heads(alice);
    expect(a2.contacts).not.toBe(a1.contacts);

    const auth = await createAuthenticator(alice);
    expect(auth.status).toBe(201);
    const a3 = await heads(alice);
    expect(a3.codes).toBe(a2.codes);
    expect((await shareCodes(alice, auth.id, bob)).status).toBe(200);
    const b3 = await heads(bob);
    expect(b3.codes).not.toBe(b2.codes);
    expect((await heads(alice)).codes).not.toBe(a3.codes); // the owner's other devices see the share
    expect((await shareCodes(alice, auth.id, bob)).status).toBe(200);
    expect((await heads(bob)).codes).not.toBe(b3.codes);
  });

  describe("waiting for a change", () => {
    const waitFor = (user: TestUser, rev: string, wait = 10) => {
      const started = Date.now();
      return call(user, "GET", `/v1/heads?wait=${wait}&rev=${rev}`).then((res) => ({ ...res, ms: Date.now() - started }));
    };
    const settle = () => new Promise((resolve) => setTimeout(resolve, 100));

    it("answers at once when the client's revision is already behind, or without one", async () => {
      const alice = await signUp("alice");
      const before = await heads(alice);
      expect((await putItem(alice, alice.personalSpaceId, alice.personalKey)).status).toBe(200);
      const res = await waitFor(alice, before.rev);
      expect(res.status).toBe(200);
      expect(res.body.rev).not.toBe(before.rev);
      expect(res.ms).toBeLessThan(1000);
      expect((await call(alice, "GET", "/v1/heads?wait=10")).body.rev).toBe(res.body.rev);
    });

    it("answers as soon as something is copied to a group", async () => {
      const alice = await signUp("alice");
      const bob = await signUp("bob");
      const group = await createGroup(alice);
      await invite(alice, group, bob);
      const before = await heads(bob);
      const waiting = waitFor(bob, before.rev);
      await settle();
      expect((await putItem(alice, group.id, group.sk)).status).toBe(200);
      const res = await waiting;
      expect(res.status).toBe(200);
      expect(res.body.heads[group.id]).toBeGreaterThan(before.heads[group.id]!);
      expect(res.ms).toBeLessThan(2000);
    });

    it("answers as soon as something is sent to a contact", async () => {
      const alice = await person("alice");
      const bob = await person("bob");
      const req = await requestContact(alice, "bob");
      await call(bob, "POST", `/v1/contacts/requests/${req.spaceId}/accept`);
      const before = await heads(bob);
      const waiting = waitFor(bob, before.rev);
      await settle();
      expect((await putItem(alice, req.spaceId, req.sk, { category: "pinned" })).status).toBe(200);
      const res = await waiting;
      expect(res.body.heads[req.spaceId]).toBeGreaterThan(before.heads[req.spaceId] ?? 0);
      expect(res.ms).toBeLessThan(2000);
    });

    it("keeps waiting through other people's writes, up to the server's cap", async () => {
      rebuild({ headsWaitSeconds: 1 });
      const alice = await signUp("alice");
      const bob = await signUp("bob");
      const before = await heads(bob);
      const waiting = waitFor(bob, before.rev, 60);
      await settle();
      expect((await putItem(alice, alice.personalSpaceId, alice.personalKey)).status).toBe(200);
      const res = await waiting;
      expect(res.status).toBe(200);
      expect(res.body.rev).toBe(before.rev);
      expect(res.ms).toBeGreaterThanOrEqual(950);
      expect(res.ms).toBeLessThan(3000);
    });

    it("hears writes made on another instance (LISTEN/NOTIFY)", async () => {
      const feeds = [await postgresChanges(pool, () => {}), await postgresChanges(pool, () => {})];
      const [one, two] = feeds.map((changes) => buildApp({ pool, storage, limits: currentLimits, keys: testKeys, changes }));
      try {
        const alice = await signUp("alice");
        const bob = await signUp("bob");
        const group = await createGroup(alice);
        await invite(alice, group, bob);
        const before = await heads(bob);
        const started = Date.now();
        const waiting = one!.inject({ method: "GET", url: `/v1/heads?wait=10&rev=${before.rev}`, headers: { authorization: `Bearer ${bob.token}` } });
        await settle();
        app = two!;
        expect((await putItem(alice, group.id, group.sk)).status).toBe(200);
        const res = await waiting;
        expect(res.json().heads[group.id]).toBeGreaterThan(before.heads[group.id]!);
        expect(Date.now() - started).toBeLessThan(2000);
      } finally {
        await Promise.all([one!.close(), two!.close()]);
        await Promise.all(feeds.map((f) => f.close()));
      }
    });

    it("holds a real HTTP request open until the write, and lets a client hang up", async () => {
      const alice = await signUp("alice");
      const bob = await signUp("bob");
      const group = await createGroup(alice);
      await invite(alice, group, bob);
      const before = await heads(bob);
      const base = await app.listen({ host: "127.0.0.1", port: 0 });
      const url = `${base}/v1/heads?wait=10&rev=${before.rev}`;
      const headers = { authorization: `Bearer ${bob.token}` };

      // A client that gives up: the server stops waiting for it.
      const gaveUp = new AbortController();
      const abandoned = fetch(url, { headers, signal: gaveUp.signal }).catch((error: Error) => error.name);
      await settle();
      gaveUp.abort();
      expect(await abandoned).toBe("AbortError");

      const started = Date.now();
      const waiting = fetch(url, { headers }).then(async (res) => ({ status: res.status, body: await res.json(), ms: Date.now() - started }));
      await new Promise((resolve) => setTimeout(resolve, 500));
      expect((await putItem(alice, group.id, group.sk)).status).toBe(200);
      const res = await waiting;
      expect(res.status).toBe(200);
      expect(res.body.heads[group.id]).toBeGreaterThan(before.heads[group.id]!);
      expect(res.ms).toBeGreaterThanOrEqual(450);
      expect(res.ms).toBeLessThan(2000);
    });

    it("lets the server close without waiting out a held request", async () => {
      const alice = await signUp("alice");
      const before = await heads(alice);
      const waiting = waitFor(alice, before.rev, 25);
      await settle();
      const started = Date.now();
      await app.close();
      expect(Date.now() - started).toBeLessThan(2000);
      expect((await waiting).body.rev).toBe(before.rev);
    });
  });

  it("is limited per session, apart from other requests", async () => {
    rebuild({ requestsPerMinute: 2, headsPerMinute: 3 });
    const alice = await signUp("alice");
    for (let i = 0; i < 3; i++) expect((await call(alice, "GET", "/v1/heads")).status).toBe(200);
    expect((await call(alice, "GET", "/v1/heads")).status).toBe(429);
    expect((await call(alice, "GET", "/v1/account")).status).toBe(200);
    const second = await logIn(alice.email, alice.password);
    expect((await call(second.body.token, "GET", "/v1/heads")).status).toBe(200);
    expect((await call(null, "GET", "/v1/heads")).status).toBe(401);
  });
});

describe("push", () => {
  /** Records what would go to APNs; answers each token as `answers` says (200 otherwise). */
  function fakeApns(answers: Record<string, PushResult> = {}) {
    const sent: PushMessage[] = [];
    const sender: PushSender = {
      async send(message) {
        sent.push(message);
        return answers[message.token] ?? { ok: true };
      },
      close() {},
    };
    return { sent, sender };
  }
  const TOKEN_A = "a".repeat(64);
  const TOKEN_B = "b".repeat(64);
  const body = (m: PushMessage) => (m.payload as { aps: { alert: { body: string } } }).aps.alert.body;
  const data = (m: PushMessage) => (m.payload as { c2?: Record<string, unknown> }).c2;

  /** A second device of the user, named. */
  async function device(user: TestUser, name: string) {
    const pre = await call(null, "POST", "/v1/auth/prelogin", { email: user.email });
    const keys = cc.passwordKeys(user.password, Buffer.from(pre.body.kdf.salt, "base64"), pre.body.kdf.iterations);
    const res = await call(null, "POST", "/v1/auth/login", { email: user.email, authKey: b64(keys.authKey), deviceName: name, platform: "ios" });
    expect(res.status).toBe(200);
    return { ...user, token: res.body.token as string };
  }

  it("registers a token per session, and says whether this server sends any", async () => {
    const alice = await signUp("alice");
    expect((await call(alice, "PUT", "/v1/push-token", { token: TOKEN_A })).body).toEqual({ enabled: false });
    expect((await call(alice, "PUT", "/v1/push-token", { token: "not hex" })).status).toBe(400);
    expect((await call(alice, "DELETE", "/v1/push-token")).status).toBe(204);
    expect((await pool.query("SELECT push_token FROM sessions WHERE uid = $1", [alice.uid])).rows).toEqual([{ push_token: null }]);
    rebuild({}, { push: fakeApns().sender });
    expect((await call(alice, "PUT", "/v1/push-token", { token: TOKEN_A.toUpperCase(), environment: "sandbox" })).body).toEqual({ enabled: true });
    expect((await pool.query("SELECT push_token, push_env FROM sessions WHERE uid = $1", [alice.uid])).rows).toEqual([{ push_token: TOKEN_A, push_env: "sandbox" }]);
  });

  it("alerts the account's other devices when a clip is copied, with the device name and the sealed item", async () => {
    const apns = fakeApns();
    rebuild({}, { push: apns.sender, pushWindowMs: 50 });
    const mac = await signUp("alice");
    const phone = await device(mac, "Roham's iPhone");
    expect((await call(phone, "PUT", "/v1/push-token", { token: TOKEN_B })).status).toBe(200);
    // The writer never alerts itself, even with a token.
    expect((await call(mac, "PUT", "/v1/push-token", { token: TOKEN_A })).status).toBe(200);
    const put = await putItem(mac, mac.personalSpaceId, mac.personalKey);
    expect(put.status).toBe(200);
    await vi.waitFor(() => expect(apns.sent).toHaveLength(1));
    const [alert] = apns.sent;
    expect(alert!.token).toBe(TOKEN_B);
    expect(alert!.collapseId).toBe(put.id);
    expect(body(alert!)).toBe("New copy from test");
    const aps = (alert!.payload as { aps: Record<string, unknown> }).aps;
    expect(aps["mutable-content"]).toBe(1);
    expect(aps["content-available"]).toBe(1);
    // The app's category (Copy and Open) and thread for copies from your other devices.
    expect(aps.category).toBe("c2.devices");
    expect(aps["thread-id"]).toBe("devices");
    expect(aps["interruption-level"]).toBeUndefined();
    const c2 = data(alert!)!;
    expect(c2).toMatchObject({ s: mac.personalSpaceId, i: put.id, c: "history", a: mac.uid, d: "test" });
    // The payload only carries ciphertext: the device opens it with the space key.
    const opened = cc.aeadOpen(cc.itemKey(mac.personalKey), Buffer.from(c2.x as string, "base64"), cc.aad.item(mac.personalSpaceId, put.id, "history"));
    expect(JSON.parse(opened.toString()).text).toBe("hi");
    // Phone to Mac: the Mac has its own live connection and no token, so nothing is sent.
    await call(mac, "DELETE", "/v1/push-token");
    await putItem(phone, mac.personalSpaceId, mac.personalKey);
    await new Promise((r) => setTimeout(r, 100));
    expect(apns.sent).toHaveLength(1);
  });

  it("alerts only for news: not for edits, old history uploads or other kinds of items", async () => {
    const apns = fakeApns();
    rebuild({}, { push: apns.sender, pushWindowMs: 10 });
    const mac = await signUp("alice");
    const phone = await device(mac, "iPhone");
    await call(phone, "PUT", "/v1/push-token", { token: TOKEN_B });
    const sortAt = Date.now();
    const first = await putItem(mac, mac.personalSpaceId, mac.personalKey, { sortAt });
    await vi.waitFor(() => expect(apns.sent).toHaveLength(1));
    await new Promise((r) => setTimeout(r, 30));
    // Labelled or saved: same sortAt, no alert. Copied again: a later sortAt, an alert.
    await putItem(mac, mac.personalSpaceId, mac.personalKey, { id: first.id, sortAt, category: "pinned", updatedAt: Date.now() + 1 });
    await putItem(mac, mac.personalSpaceId, mac.personalKey, { sortAt: Date.now() - 10 * 60_000 });
    await putItem(mac, mac.personalSpaceId, mac.personalKey, { category: "snippet", payload: { v: 1, type: "snippet", name: "x", keyword: "x", body: "x" } });
    await new Promise((r) => setTimeout(r, 60));
    expect(apns.sent).toHaveLength(1);
    await putItem(mac, mac.personalSpaceId, mac.personalKey, { id: first.id, sortAt: sortAt + 5, category: "pinned", updatedAt: Date.now() + 2 });
    await vi.waitFor(() => expect(apns.sent).toHaveLength(2));
  });

  it("sums up a burst into one alert per device", async () => {
    const apns = fakeApns();
    rebuild({}, { push: apns.sender, pushWindowMs: 150 });
    const mac = await signUp("alice");
    const phone = await device(mac, "iPhone");
    await call(phone, "PUT", "/v1/push-token", { token: TOKEN_B });
    for (let i = 0; i < 4; i++) await putItem(mac, mac.personalSpaceId, mac.personalKey);
    await vi.waitFor(() => expect(apns.sent).toHaveLength(2), { timeout: 2000 });
    expect(body(apns.sent[0]!)).toBe("New copy from test");
    expect(body(apns.sent[1]!)).toBe("3 new copies from test");
    // A summary names no item, so it can't replace one or be copied, and it's quiet.
    expect(data(apns.sent[1]!)).toBeUndefined();
    expect(apns.sent[1]!.collapseId).toBeUndefined();
    const aps = (apns.sent[1]!.payload as { aps: Record<string, unknown> }).aps;
    expect(aps.category).toBe("c2.devices.open");
    expect(aps["interruption-level"]).toBe("passive");
  });

  it("alerts other members of a group by name, and forgets tokens APNs says are dead", async () => {
    const apns = fakeApns({ [TOKEN_B]: { ok: false, status: 410, reason: "Unregistered", unregistered: true } });
    rebuild({}, { push: apns.sender, pushWindowMs: 10 });
    const alice = await signUp("alice", "pw-alice", { username: "alice" });
    const bob = await signUp("bob");
    const group = await createGroup(alice);
    expect((await invite(alice, group, bob)).status).toBe(201);
    await call(bob, "PUT", "/v1/push-token", { token: TOKEN_B });
    await putItem(alice, group.id, group.sk);
    await vi.waitFor(() => expect(apns.sent).toHaveLength(1));
    expect(body(apns.sent[0]!)).toBe("alice shared a copy");
    const aps = (apns.sent[0]!.payload as { aps: Record<string, unknown> }).aps;
    expect(aps.category).toBe("c2.groups");
    expect(aps["thread-id"]).toBe(`groups:${group.id}`);
    await vi.waitFor(async () =>
      expect((await pool.query("SELECT push_token FROM sessions WHERE uid = $1", [bob.uid])).rows).toEqual([{ push_token: null }]));
  });

  it("leaves out the sources a device switched off", async () => {
    const apns = fakeApns();
    rebuild({}, { push: apns.sender, pushWindowMs: 10 });
    const alice = await signUp("alice", "pw-alice", { username: "alice" });
    const phone = await device(alice, "iPhone");
    const bob = await signUp("bob", "pw-bob", { username: "bob" });
    const group = await createGroup(bob);
    expect((await invite(bob, group, alice)).status).toBe(201);
    expect((await call(phone, "PUT", "/v1/push-token", { token: TOKEN_B, off: ["groups", "nonsense"] })).status).toBe(400);
    expect((await call(phone, "PUT", "/v1/push-token", { token: TOKEN_B, off: ["groups", "groups"] })).status).toBe(200);
    expect((await pool.query("SELECT push_off FROM sessions WHERE push_token = $1", [TOKEN_B])).rows).toEqual([{ push_off: ["groups"] }]);
    // Groups off: bob's copy in the group isn't sent; alice's own copy on her Mac is.
    await putItem(bob, group.id, group.sk);
    await putItem(alice, alice.personalSpaceId, alice.personalKey);
    await vi.waitFor(() => expect(apns.sent).toHaveLength(1));
    await new Promise((r) => setTimeout(r, 40));
    expect(apns.sent.map(body)).toEqual(["New copy from test"]);
    // Registering again without `off` turns everything back on.
    await call(phone, "PUT", "/v1/push-token", { token: TOKEN_B, off: ["devices"] });
    await putItem(alice, alice.personalSpaceId, alice.personalKey);
    await putItem(bob, group.id, group.sk);
    await vi.waitFor(() => expect(apns.sent).toHaveLength(2));
    expect(body(apns.sent[1]!)).toBe("bob shared a copy");
    await call(phone, "PUT", "/v1/push-token", { token: TOKEN_B });
    expect((await pool.query("SELECT push_off FROM sessions WHERE push_token = $1", [TOKEN_B])).rows).toEqual([{ push_off: [] }]);
  });

  it("moves a token to the session that registers it last", async () => {
    rebuild({}, { push: fakeApns().sender });
    const alice = await signUp("alice");
    const again = await device(alice, "iPhone");
    await call(alice, "PUT", "/v1/push-token", { token: TOKEN_A });
    await call(again, "PUT", "/v1/push-token", { token: TOKEN_A });
    const { rows } = await pool.query("SELECT device_name, push_token FROM sessions WHERE uid = $1 ORDER BY device_name", [alice.uid]);
    expect(rows).toEqual([{ device_name: "iPhone", push_token: TOKEN_A }, { device_name: "test", push_token: null }]);
  });
});
