import { buildApp } from "./app.js";
import { config, features, googleClientIds, limits, serverSecret, trustProxyHops } from "./config.js";
import { migrate, openPool } from "./db.js";
import { diskStorage } from "./diskStorage.js";
import { postgresChanges } from "./changes.js";
import { gcsStorage } from "./services.js";
import { migrateEmails, serverKeys } from "./keys.js";
import { googleVerifier } from "./google.js";
import { apnsConfig, apnsSender } from "./apns.js";
import { originVerifier } from "./origin.js";
import { OriginIdentity } from "../vendor/origin-identity.js";

const c = config();
const l = limits();
// Fails before anything listens: emails and recovery escrow shares are encrypted with it.
const keys = serverKeys(serverSecret());
const { pool, close } = await openPool();
const applied = await migrate(pool);
const emails = await migrateEmails(pool, keys);
const changes = await postgresChanges(pool, (error) => console.error("change feed:", error));

// Cloud Run keeps blobs in a bucket; a self-hosted server keeps them on its own disk.
const disk = c.blobDir ? diskStorage({ dir: c.blobDir, publicUrl: required("PUBLIC_URL", c.publicUrl), signingKey: required("BLOB_SIGNING_KEY", c.blobSigningKey), maxBytes: l.blobBytes }) : undefined;
// Push to iOS devices only with an APNs key (PROTOCOL.md → Push); without one, nothing is sent.
const apns = apnsConfig();
// Sign in with Origin only with the client secret (IDENTITY_CLIENT_SECRET from identity-client.sh);
// IDENTITY_URL is where this server reaches identity (default http://127.0.0.1:7120).
const identitySecret = process.env.IDENTITY_CLIENT_SECRET;
const origin = identitySecret
  ? originVerifier(new OriginIdentity({ clientId: process.env.IDENTITY_CLIENT_ID ?? "clipboard2", clientSecret: identitySecret }))
  : undefined;
const app = buildApp({
  pool,
  storage: disk?.storage ?? gcsStorage(c.bucket),
  limits: l,
  logger: true,
  keys,
  features: features(),
  google: googleVerifier({ clientIds: googleClientIds() }),
  origin,
  changes,
  push: apns && apnsSender(apns),
  trustProxyHops: trustProxyHops(),
});
await disk?.routes(app);
app.log.info(apns ? { push: "apns", environment: apns.environment } : { push: "off" }, "push notifications");
app.log.info({ origin: origin ? "on" : "off" }, "sign in with Origin");
if (applied.length) app.log.info({ applied }, "migrations applied");
if (emails) app.log.info({ emails }, "emails encrypted");

const shutdown = async () => {
  await app.close();
  await changes.close();
  await close();
  process.exit(0);
};
process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);

await app.listen({ host: "0.0.0.0", port: c.port });

function required(name: string, value: string | undefined): string {
  if (!value) throw new Error(`${name} must be set when BLOB_DIR is`);
  return value;
}
