// The share page (docs/features/sharing.md → The page): reads the key from the fragment, fetches
// the sealed item, decrypts it here and shows it. The key is never sent anywhere. Decrypted text
// only ever goes through textContent.
import { openShare, parseFragment } from "./share-crypto.js";

const $ = (id) => document.getElementById(id);

/** Formats a browser can show in an <img>; anything else (SVG included) is offered as a file. */
const IMAGE_TYPES = new Set(["image/png", "image/jpeg", "image/gif", "image/webp", "image/heic", "image/heif", "image/avif", "image/bmp", "image/tiff"]);

const MESSAGES = {
  expired: ["This link expired", "Ask the sender for a new one.", "warning"],
  opened: ["This link was already opened", "It worked once and is gone now. Ask the sender to share it again.", "warning"],
  notFound: ["Nothing here", "This link doesn't exist, or it expired a while ago.", "quiet"],
  noKey: ["This link is incomplete", "Its key is missing. Copy the whole link, including everything after #.", "danger"],
  damaged: ["Couldn't decrypt this", "The link is damaged or incomplete. Copy the whole link and try again.", "danger"],
  unsupported: ["Can't show this item", "It was shared from a newer Clipboard2. Update the app to open it.", "quiet"],
  rateLimited: ["Too many tries", "Wait a minute, then reload the page.", "warning"],
  offline: ["You're offline", "Check your connection, then reload the page.", "quiet"],
  failed: ["Something went wrong", "The server couldn't be reached. Try again in a moment.", "danger"],
};

// MARK: States

function show(id) {
  for (const section of ["loading", "gate", "message", "item"]) $(section).hidden = section !== id;
  setWire(id === "loading" ? "loading" : "");
}

/** The wire runs while something loads, and takes the colour of what went wrong. */
function setWire(state) {
  $("wire").setAttribute("class", `wire ${state}`.trim());
}

function showMessage(name) {
  const [title, text, tone] = MESSAGES[name];
  $("message-title").textContent = title;
  $("message-text").textContent = text;
  show("message");
  setWire(tone);
}

// MARK: Building blocks

function el(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

/** A word, or the page's one sign for the next step. */
function button(label, onClick, sign = false) {
  const node = el("button", sign ? "sign" : "word", label);
  node.type = "button";
  node.addEventListener("click", onClick);
  return node;
}

/** Copy with a short "Copied" on the button itself. */
function copyButton(value, sign = false) {
  const label = "Copy";
  const node = button(label, async () => {
    try {
      await navigator.clipboard.writeText(value);
      node.textContent = "Copied";
      node.classList.add("done");
    } catch {
      node.textContent = "Select and copy";
    }
    setTimeout(() => {
      node.textContent = label;
      node.classList.remove("done");
    }, 1500);
  }, sign);
  return node;
}

function actions(...buttons) {
  const row = el("div", "actions");
  row.append(...buttons.filter(Boolean));
  return row;
}

/** A labelled value; secrets in monospace, with Copy as a word or as the page's sign. */
function field(label, value, { secret = false, copy = false, sign = false } = {}) {
  const box = el("div", "field");
  box.append(el("span", "label", label), el("span", secret ? "value secret" : "value", value));
  if (copy) box.append(actions(copyButton(value, sign)));
  return box;
}

function saveLink(blob, name) {
  const link = el("a", "sign", "Save");
  link.href = URL.createObjectURL(blob);
  link.download = name;
  return link;
}

function formatSize(bytes) {
  if (bytes < 1024) return `${bytes} bytes`;
  const units = ["KB", "MB", "GB"];
  let value = bytes / 1024;
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return `${value.toFixed(value < 10 ? 1 : 0)} ${units[unit]}`;
}

const str = (value) => (typeof value === "string" ? value : "");

// MARK: Items

function renderText(header) {
  const text = str(header.text);
  const share = navigator.share ? button("Share", () => navigator.share({ text }).catch(() => {})) : null;
  return [el("p", "kind", "Text"), el("div", "text", text), actions(copyButton(text, true), share)];
}

function renderSecret(header) {
  return [el("p", "kind", "Secret"), el("h2", "", str(header.name) || "Secret"), field("Value", str(header.value), { secret: true, copy: true, sign: true })];
}

function renderPassword(header) {
  const nodes = [el("p", "kind", "Password"), el("h2", "", str(header.name) || "Password")];
  if (header.username) nodes.push(field("Username", str(header.username), { copy: true }));
  nodes.push(field("Password", str(header.password), { secret: true, copy: true, sign: true }));
  const sites = Array.isArray(header.urls) ? header.urls.filter((u) => typeof u === "string" && u) : [];
  if (sites.length) {
    const box = el("div", "field");
    const list = el("ul", "sites");
    // Plain text, never links: a shared item shouldn't send anyone anywhere.
    for (const site of sites) list.append(el("li", "", site));
    box.append(el("span", "label", sites.length === 1 ? "Website" : "Websites"), list);
    nodes.push(box);
  }
  if (header.notes) nodes.push(field("Notes", str(header.notes)));
  return nodes;
}

function renderWifi(header) {
  const security = str(header.security) || "WPA2";
  const nodes = [el("p", "kind", "Wi-Fi network"), el("h2", "", str(header.name) || str(header.ssid))];
  nodes.push(field("Network name", str(header.ssid), { copy: true }));
  nodes.push(field("Security", security === "none" ? "None" : security));
  if (header.hidden === true) nodes.push(field("Hidden network", "Yes"));
  if (security !== "none" && header.password) nodes.push(field("Password", str(header.password), { secret: true, copy: true, sign: true }));
  if (/^[A-Za-z0-9+/]+={0,2}$/.test(str(header.qr))) {
    const qr = el("div", "qr");
    const image = el("img");
    image.src = "data:image/png;base64," + header.qr;
    image.alt = "Join QR code";
    qr.append(image, el("p", "soft", "Scan with a phone camera to join"));
    nodes.push(qr);
  }
  return nodes;
}

function renderFile(header, bytes) {
  const name = str(header.name) || "File";
  // Typed as plain bytes so the browser saves it instead of rendering it on this page's origin.
  const blob = new Blob([bytes], { type: "application/octet-stream" });
  return [el("p", "kind", "File"), el("h2", "", name), field("Size", formatSize(bytes.length)), actions(saveLink(blob, name))];
}

function renderImage(header, bytes) {
  const mime = str(header.mime);
  if (!IMAGE_TYPES.has(mime)) return renderFile(header, bytes);
  const name = str(header.name) || "Image";
  const blob = new Blob([bytes], { type: mime });
  const image = el("img", "preview");
  image.src = URL.createObjectURL(blob);
  image.alt = name;
  const file = new File([blob], name, { type: mime });
  const canShare = navigator.canShare?.({ files: [file] }) === true;
  const share = canShare ? button("Share", () => navigator.share({ files: [file], title: name }).catch(() => {})) : null;
  return [el("p", "kind", "Image"), image, actions(saveLink(blob, name), share)];
}

const RENDERERS = { text: renderText, secret: renderSecret, password: renderPassword, wifi: renderWifi, image: renderImage, file: renderFile };

function renderItem(header, file) {
  const render = RENDERERS[header.type];
  // An image or file header without bytes (kind "text") is as unknown as a new type.
  if (!render || (file === null) !== (header.type !== "image" && header.type !== "file")) return showMessage("unsupported");
  $("item").replaceChildren(...render(header, file));
  show("item");
}

// MARK: Flow

async function fetchShare(id) {
  let response;
  try {
    response = await fetch("../v1/shares/" + encodeURIComponent(id), { cache: "no-store", credentials: "omit" });
  } catch {
    return { state: navigator.onLine === false ? "offline" : "failed" };
  }
  if (response.status === 404) return { state: "notFound" };
  if (response.status === 429) return { state: "rateLimited" };
  if (response.status === 410) {
    const body = await response.json().catch(() => ({}));
    return { state: body.error === "opened" ? "opened" : "expired" };
  }
  if (!response.ok) return { state: "failed" };
  try {
    return { kind: response.headers.get("x-share-kind"), sealed: new Uint8Array(await response.arrayBuffer()) };
  } catch {
    return { state: navigator.onLine === false ? "offline" : "failed" };
  }
}

async function open(id, link) {
  show("loading");
  const share = await fetchShare(id);
  // A one-time link is used up now; a reload would only say so. Drop the key from the address bar.
  if (link.oneTime) history.replaceState(null, "", location.pathname + location.search);
  if (share.state) return showMessage(share.state);
  let opened;
  try {
    opened = await openShare(link.key, share.sealed, share.kind);
  } catch {
    return showMessage("damaged");
  }
  renderItem(opened.header, opened.file);
}

function start() {
  const id = decodeURIComponent(location.pathname.split("/").pop() ?? "");
  const link = parseFragment(location.hash);
  if (!link) return showMessage("noKey");
  if (!link.oneTime) return open(id, link);
  // Link previews and mail scanners that run scripts would otherwise use up a one-time link.
  show("gate");
  const openButton = $("open");
  openButton.addEventListener("click", () => open(id, link), { once: true });
  openButton.focus();
}

start();
