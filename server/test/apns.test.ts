import { describe, expect, it } from "vitest";
import { generateKeyPairSync } from "node:crypto";
import { apnsConfig } from "../src/apns.js";

describe("APNs configuration", () => {
  const pem = generateKeyPairSync("ec", { namedCurve: "prime256v1" }).privateKey.export({ type: "pkcs8", format: "pem" }).toString();
  const env = { APNS_KEY_ID: "ABC123DEFG", APNS_TEAM_ID: "XWTH2647FF", APNS_TOPIC: "at.softmaze.Clippy.ios", APNS_KEY_BASE64: Buffer.from(pem).toString("base64") };

  it("is off unless key, key id, team and topic are all set", () => {
    expect(apnsConfig({})).toBeUndefined();
    expect(apnsConfig({ ...env, APNS_KEY_BASE64: "" })).toBeUndefined();
    expect(apnsConfig({ ...env, APNS_TOPIC: undefined })).toBeUndefined();
  });

  it("decodes the .p8 from base64 and defaults to production", () => {
    expect(apnsConfig(env)).toEqual({ keyId: "ABC123DEFG", teamId: "XWTH2647FF", topic: "at.softmaze.Clippy.ios", key: pem, environment: "production" });
    expect(apnsConfig({ ...env, APNS_ENV: "sandbox" })?.environment).toBe("sandbox");
  });

  it("refuses a value that isn't a base64 .p8", () => {
    expect(() => apnsConfig({ ...env, APNS_KEY_BASE64: Buffer.from("nope").toString("base64") })).toThrow(/APNS_KEY_BASE64/);
  });
});
