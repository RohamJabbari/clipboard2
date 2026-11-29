import { connect, constants, type ClientHttp2Session } from "node:http2";
import { createPrivateKey, sign, type KeyObject } from "node:crypto";

// Apple Push Notification service over HTTP/2 with a token (.p8) key (PROTOCOL.md → Push).

export type PushEnvironment = "production" | "sandbox";

export interface PushMessage {
  token: string;
  environment: PushEnvironment;
  payload: object;
  /** Replaces an earlier notification with the same id on the device. */
  collapseId?: string;
}

/** `unregistered`: the token is dead (app removed, or for another app); stop sending to it. */
export type PushResult = { ok: true } | { ok: false; status: number; reason: string; unregistered: boolean };

export interface PushSender {
  send(message: PushMessage): Promise<PushResult>;
  close(): void;
}

export interface ApnsConfig {
  keyId: string;
  teamId: string;
  /** The .p8 file's contents (PEM). */
  key: string;
  topic: string;
  /** For tokens registered without one. */
  environment: PushEnvironment;
}

/**
 * APNS_KEY_ID, APNS_TEAM_ID, APNS_KEY_BASE64 (base64 of the .p8 file, since env files hold one
 * line), APNS_TOPIC and APNS_ENV. Undefined unless the key, its id, team and topic are all set.
 */
export function apnsConfig(env: NodeJS.ProcessEnv = process.env): ApnsConfig | undefined {
  const { APNS_KEY_ID: keyId, APNS_TEAM_ID: teamId, APNS_KEY_BASE64: encoded, APNS_TOPIC: topic } = env;
  if (!keyId || !teamId || !encoded || !topic) return undefined;
  const key = Buffer.from(encoded, "base64").toString("utf8");
  if (!key.includes("BEGIN PRIVATE KEY")) throw new Error("APNS_KEY_BASE64 must be the base64 of the .p8 file");
  const environment = env.APNS_ENV === "sandbox" ? "sandbox" : "production";
  return { keyId, teamId, key, topic, environment };
}

const HOSTS: Record<PushEnvironment, string> = {
  production: "https://api.push.apple.com",
  sandbox: "https://api.sandbox.push.apple.com",
};
/** Apple wants a new provider token at most every 20 and at least every 60 minutes. */
const TOKEN_MINUTES = 40;
const b64url = (data: Buffer | string) => Buffer.from(data).toString("base64url");

export function apnsSender(config: ApnsConfig): PushSender {
  const key: KeyObject = createPrivateKey(config.key);
  let jwt: { value: string; at: number } | undefined;
  const sessions = new Map<PushEnvironment, ClientHttp2Session>();

  const providerToken = () => {
    const now = Date.now();
    if (jwt && now - jwt.at < TOKEN_MINUTES * 60_000) return jwt.value;
    const head = b64url(JSON.stringify({ alg: "ES256", kid: config.keyId }));
    const claims = b64url(JSON.stringify({ iss: config.teamId, iat: Math.floor(now / 1000) }));
    const signature = sign("sha256", Buffer.from(`${head}.${claims}`), { key, dsaEncoding: "ieee-p1363" });
    jwt = { value: `${head}.${claims}.${b64url(signature)}`, at: now };
    return jwt.value;
  };

  const session = (environment: PushEnvironment) => {
    const open = sessions.get(environment);
    if (open && !open.closed && !open.destroyed) return open;
    const fresh = connect(HOSTS[environment]);
    fresh.on("error", () => sessions.delete(environment));
    fresh.on("close", () => sessions.delete(environment));
    // Idle connections are dropped rather than kept alive with pings.
    fresh.setTimeout(10 * 60_000, () => fresh.close());
    sessions.set(environment, fresh);
    return fresh;
  };

  return {
    send: (message) =>
      new Promise<PushResult>((resolve) => {
        let request;
        try {
          request = session(message.environment).request({
            [constants.HTTP2_HEADER_METHOD]: "POST",
            [constants.HTTP2_HEADER_PATH]: `/3/device/${message.token}`,
            authorization: `bearer ${providerToken()}`,
            "apns-topic": config.topic,
            "apns-push-type": "alert",
            "apns-priority": "10",
            // An hour later the copy isn't news any more.
            "apns-expiration": String(Math.floor(Date.now() / 1000) + 3600),
            ...(message.collapseId ? { "apns-collapse-id": message.collapseId.slice(0, 64) } : {}),
          });
        } catch (error) {
          return resolve({ ok: false, status: 0, reason: String(error), unregistered: false });
        }
        let status = 0;
        let body = "";
        request.setEncoding("utf8");
        request.on("response", (headers) => (status = Number(headers[constants.HTTP2_HEADER_STATUS])));
        request.on("data", (chunk: string) => (body += chunk));
        request.on("error", (error) => resolve({ ok: false, status, reason: String(error), unregistered: false }));
        request.on("end", () => {
          if (status === 200) return resolve({ ok: true });
          let reason = "";
          try {
            reason = (JSON.parse(body) as { reason?: string }).reason ?? "";
          } catch {}
          const unregistered = status === 410 || ["BadDeviceToken", "DeviceTokenNotForTopic", "Unregistered"].includes(reason);
          resolve({ ok: false, status, reason, unregistered });
        });
        request.setTimeout(15_000, () => request.close(constants.NGHTTP2_CANCEL));
        request.end(JSON.stringify(message.payload));
      }),
    close: () => {
      for (const open of sessions.values()) open.close();
      sessions.clear();
    },
  };
}
