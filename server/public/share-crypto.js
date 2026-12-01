// The share page's cryptography (docs/features/sharing.md → Cryptography): pure functions on
// bytes, no DOM, so the server's tests run them against docs/sync/test-vectors.json.

const AEAD_VERSION = 0x01;
const NONCE_BYTES = 12;
const TAG_BYTES = 16;
const KEY_BYTES = 32;

/** RFC 4648 §5 without padding. Null for anything else. */
export function base64urlDecode(text) {
  if (!/^[A-Za-z0-9_-]*$/.test(text) || text.length % 4 === 1) return null;
  const binary = atob(text.replace(/-/g, "+").replace(/_/g, "/"));
  return Uint8Array.from(binary, (c) => c.charCodeAt(0));
}

/** `#k=<key>&o=1` → `{key, oneTime}`; null when the link has no usable key. */
export function parseFragment(hash) {
  const params = new URLSearchParams(hash.replace(/^#/, ""));
  const key = base64urlDecode(params.get("k") ?? "");
  if (!key || key.length !== KEY_BYTES) return null;
  return { key, oneTime: params.get("o") === "1" };
}

/** AES-256-GCM, `0x01 ‖ nonce(12) ‖ ciphertext ‖ tag(16)`, AAD `c2/share/v1/<kind>`. Rejects if damaged. */
export async function openSealed(keyBytes, sealed, kind) {
  if (sealed.length < 1 + NONCE_BYTES + TAG_BYTES || sealed[0] !== AEAD_VERSION) throw new Error("not an AEAD envelope");
  const key = await crypto.subtle.importKey("raw", keyBytes, "AES-GCM", false, ["decrypt"]);
  const plaintext = await crypto.subtle.decrypt(
    { name: "AES-GCM", iv: sealed.subarray(1, 1 + NONCE_BYTES), additionalData: new TextEncoder().encode("c2/share/v1/" + kind), tagLength: 128 },
    key,
    sealed.subarray(1 + NONCE_BYTES),
  );
  return new Uint8Array(plaintext);
}

/** `file` plaintext: header JSON, one 0x00, the file's bytes. JSON never holds a raw 0x00. */
export function splitFile(plaintext) {
  const end = plaintext.indexOf(0);
  if (end < 0) throw new Error("no header terminator");
  return { header: plaintext.subarray(0, end), bytes: plaintext.subarray(end + 1) };
}

function parseHeader(bytes) {
  const header = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
  if (typeof header !== "object" || header === null || typeof header.type !== "string") throw new Error("bad header");
  return header;
}

/** Decrypts a share: `{header, file}`, `file` only for kind `file`. */
export async function openShare(keyBytes, sealed, kind) {
  const plaintext = await openSealed(keyBytes, sealed, kind);
  if (kind !== "file") return { header: parseHeader(plaintext), file: null };
  const { header, bytes } = splitFile(plaintext);
  return { header: parseHeader(header), file: bytes };
}
