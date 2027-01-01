// Makes the dashboard's database key and stores it in the Worker as SUPABASE_DASH_JWT. Nothing is printed or saved.
//
// The key is a token whose role is coach_dash: it can read the metric cache, the catalog and tags, run the
// statistics functions, and save widgets and layouts. It cannot read raw Oura/Garmin/Hevy data or change anything else.
//
// Run it from the worker folder:   node scripts/new-dash-key.mjs
//   1. Supabase dashboard > Project Settings > JWT Keys > "Legacy JWT Secret" > Reveal > copy it.
//   2. Run the command. It reads the secret from the clipboard (no pasting), then clears the clipboard.
//      If the clipboard doesn't hold it, it asks you to paste instead: right-click (or Ctrl+V) pastes,
//      and a * appears per character so you can see the paste worked.
//   3. It tests the new key against Supabase BEFORE storing it. A wrong secret stores nothing.
// The secret is used once in memory and is not stored anywhere. The key expires in 365 days (Claude keeps a reminder).
import { createHmac } from "node:crypto";
import { spawn, execFileSync } from "node:child_process";
import { readFileSync, existsSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const DAYS = 365;

function fail(msg) { console.error(`\n${msg}\nNothing was stored.`); process.exit(1); }
const plausible = (s) => typeof s === "string" && s.length >= 32 && s.length <= 200 && !/\s/.test(s);

const cfg = readFileSync(join(ROOT, "wrangler.jsonc"), "utf8");
const URL_ = cfg.match(/"SUPABASE_URL"\s*:\s*"([^"]+)"/)?.[1];
const PUB = cfg.match(/"SUPABASE_PUBLISHABLE_KEY"\s*:\s*"([^"]+)"/)?.[1];
const REF = URL_?.match(/^https:\/\/([a-z0-9]+)\.supabase\.co/)?.[1];
if (!URL_ || !PUB || !REF) fail("Couldn't read SUPABASE_URL / SUPABASE_PUBLISHABLE_KEY from wrangler.jsonc.");

function readClipboard() {
  try {
    if (process.platform === "win32") return execFileSync("powershell.exe", ["-NoProfile", "-Command", "Get-Clipboard -Raw"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
    if (process.platform === "darwin") return execFileSync("pbpaste", { encoding: "utf8" }).trim();
  } catch { /* fall through to the prompt */ }
  return "";
}
function clearClipboard() {
  try {
    if (process.platform === "win32") execFileSync("powershell.exe", ["-NoProfile", "-Command", "Set-Clipboard -Value ' '"], { stdio: "ignore" });
    else if (process.platform === "darwin") execFileSync("pbcopy", { input: "" });
  } catch { /* not critical */ }
}

// Masked prompt: a * per character, accepts pasted text and Backspace; Enter finishes, Ctrl+C quits.
function askMasked(question) {
  return new Promise((resolve) => {
    const stdin = process.stdin;
    if (!stdin.isTTY) { let d = ""; stdin.setEncoding("utf8"); stdin.on("data", (c) => (d += c)); stdin.on("end", () => resolve(d.trim())); return; }
    process.stdout.write(question);
    let val = "";
    const done = () => { stdin.setRawMode(false); stdin.pause(); stdin.removeListener("data", on); process.stdout.write("\n"); };
    const on = (chunk) => {
      for (const ch of chunk) {
        if (ch === "\u0003") { done(); fail("Cancelled."); }
        else if (ch === "\r" || ch === "\n") { done(); return resolve(val.trim()); }
        else if (ch === "\u0008" || ch === "\u007f") { if (val) { val = val.slice(0, -1); process.stdout.write("\b \b"); } }
        else if (ch === "\u0016") process.stdout.write(`\n(Ctrl+V didn't paste here: right-click to paste instead.)\n${question}${"*".repeat(val.length)}`);
        else if (ch >= " ") { val += ch; process.stdout.write("*"); }
      }
    };
    stdin.setRawMode(true); stdin.setEncoding("utf8"); stdin.on("data", on); stdin.resume();
  });
}

const b64 = (o) => Buffer.from(JSON.stringify(o)).toString("base64url");

let secret = readClipboard();
if (plausible(secret)) {
  console.log(`Read a ${secret.length}-character secret from the clipboard (clipboard now cleared).`);
  clearClipboard();
} else {
  secret = await askMasked("Paste the Legacy JWT Secret (right-click or Ctrl+V), then Enter: ");
}
if (!plausible(secret)) fail(secret ? `That doesn't look like the JWT secret (${secret.length} characters; expected 32 or more with no spaces).` : "No secret was entered.");

const now = Math.floor(Date.now() / 1000);
const exp = now + DAYS * 86400;
const head = b64({ alg: "HS256", typ: "JWT" });
const body = b64({ iss: "supabase", ref: REF, role: "coach_dash", iat: now, exp });
let token = `${head}.${body}.${createHmac("sha256", secret).update(`${head}.${body}`).digest("base64url")}`;
secret = "";

// Test the key against Supabase before storing it: it must be able to list the dashboards.
process.stdout.write("Testing the key against Supabase... ");
let res;
try {
  res = await fetch(`${URL_}/rest/v1/rpc/dash_list`, {
    method: "POST",
    headers: { apikey: PUB, Authorization: `Bearer ${token}`, "content-type": "application/json" },
    body: "{}",
  });
} catch (e) { fail(`couldn't reach Supabase (${e.message}). Check the connection and try again.`); }
if (!res.ok) {
  const text = (await res.text()).slice(0, 200);
  if (res.status === 401 || /JWS|signature|JWT/i.test(text)) fail("Supabase rejected the key: that isn't the project's Legacy JWT Secret. Copy it again (Project Settings > JWT Keys > Legacy JWT Secret > Reveal).");
  fail(`Supabase answered ${res.status}: ${text}`);
}
const list = await res.json().catch(() => null);
const n = Array.isArray(list) ? list.length : "?";
console.log(`OK (${n} dashboard${n === 1 ? "" : "s"} visible).`);

// Store it: run this folder's wrangler with node directly (no Windows shell in between), key on stdin.
const wranglerJs = join(ROOT, "node_modules", "wrangler", "bin", "wrangler.js");
if (!existsSync(wranglerJs)) fail("wrangler isn't installed in this folder. Run `npm install` first.");
const child = spawn(process.execPath, [wranglerJs, "secret", "put", "SUPABASE_DASH_JWT"], {
  cwd: ROOT, stdio: ["pipe", "inherit", "inherit"],
});
child.stdin.end(token);
token = "";
child.on("exit", (code) => {
  if (code === 0) console.log(`\nSUPABASE_DASH_JWT is stored in your Worker (tested OK; expires ${new Date(exp * 1000).toISOString().slice(0, 10)}).`);
  else console.error("\nStoring the key failed; the Worker keeps whatever it had before.");
  process.exit(code ?? 1);
});
