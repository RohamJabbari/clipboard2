// Lists Clipboard2 accounts for linking to Origin Identity (docs/features/origin-identity.md →
// Linking existing accounts). Origin's `link` import needs a password hash, which Clipboard2 never
// has, so accounts are linked one by one with `link-user`. This prints those commands for the
// operator to review and run on the server; it changes nothing itself.
//
//   npm run identity-export -- --as <clipboard2 username or email>=<origin username> [--as …] [--jsonl]
//
// Only accounts named with --as get a command. The rest are printed commented out: a matching
// username at Origin proves nothing (anyone can sign up there), so confirm who it is first.
// --jsonl prints {app_user_id, username, email} per account instead. Needs the server's
// DATABASE_URL and SERVER_SECRET (emails are stored encrypted).
import { openPool } from "../src/db.js";
import { serverSecret } from "../src/config.js";
import { decryptEmail, serverKeys } from "../src/keys.js";

const ORIGIN_USERNAME = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/;

/** `--as name=originName` pairs, keyed by the lowercased Clipboard2 username or email. */
function parseArgs(argv: string[]) {
  const as = new Map<string, string>();
  let jsonl = false;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    if (arg === "--jsonl") jsonl = true;
    else if (arg === "--as" && argv[i + 1]?.includes("=")) {
      const [from, to] = argv[++i]!.split("=", 2) as [string, string];
      if (!ORIGIN_USERNAME.test(to)) throw new Error(`not an Origin username: ${to}`);
      as.set(from.trim().toLowerCase(), to);
    } else throw new Error(`unknown argument: ${arg}`);
  }
  return { as, jsonl };
}

const { as, jsonl } = parseArgs(process.argv.slice(2));
const keys = serverKeys(serverSecret());
const { pool, close } = await openPool();
try {
  const { rows } = await pool.query<{ uid: string; username: string | null; email: string | null; email_enc: Buffer | null; identity_sub: string | null }>(
    "SELECT uid, username, email, email_enc, identity_sub FROM users ORDER BY created_at",
  );
  const named = new Set<string>();
  if (!jsonl) {
    console.log("# Clipboard2 accounts to link to Origin Identity (client clipboard2). Review, then run on the server.");
    console.log("# Commented lines: confirm the person's Origin username first, then fill it in.");
  }
  for (const r of rows) {
    const email = r.email_enc ? decryptEmail(keys, r.email_enc) : r.email;
    if (jsonl) {
      console.log(JSON.stringify({ app_user_id: r.uid, username: r.username, email }));
      continue;
    }
    const who = `${r.username ?? "(no username)"} <${email ?? "no email"}>`;
    if (r.identity_sub) {
      console.log(`# ${who}: already linked to Origin account ${r.identity_sub}`);
      continue;
    }
    const target = [r.username, email].map((v) => v?.toLowerCase()).find((v) => v !== undefined && as.has(v));
    if (target) named.add(target);
    const command = `docker exec identity origin-identity-server link-user clipboard2 ${target ? as.get(target) : "<origin-username>"} ${r.uid}`;
    console.log(target ? `${command}   # ${who}` : `# ${command}   # ${who}`);
  }
  for (const name of as.keys()) if (!named.has(name)) console.error(`no unlinked Clipboard2 account matches --as ${name}`);
} finally {
  await close();
}
