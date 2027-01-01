#!/usr/bin/env node
// Signs a GitHub release, uploads it to the server and can push it to everyone. See README.md.
import { execFileSync } from "node:child_process";
import { createHash, createPrivateKey, createPublicKey, generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";

const REPO = "luvai-052/squeeze";
const SERVER = process.env.SQUEEZE_SERVER ?? "https://squeeze-api.luvai.dev";
const DIR = process.env.SQUEEZE_KEYS ?? join(homedir(), ".config", "squeeze-release");
const KEY = join(DIR, "release-key.pem"), TOKEN = join(DIR, "admin-password");
const fail = (m) => { console.error(m); process.exit(1); };
const run = (cmd, ...args) => execFileSync(cmd, args, { encoding: "utf8" }).trim();
const publicKey = () => createPublicKey(createPrivateKey(readFileSync(KEY))).export({ format: "der", type: "spki" }).subarray(-32).toString("base64");

async function post(body) {
  const r = await fetch(`${SERVER}/v1/release`, {
    method: "POST", body: JSON.stringify(body),
    headers: { authorization: `Bearer ${readFileSync(TOKEN, "utf8").trim()}`, "content-type": "application/json" },
  });
  const text = await r.text();
  if (!r.ok) fail(`Server said ${r.status}: ${text}`);
}

/** What the "Push to everyone" button does, then checks what a Mac on an older version is offered. */
async function goLive(version) {
  const r = await fetch(SERVER, {
    method: "POST", redirect: "manual", body: new URLSearchParams({ action: "push", version }),
    headers: { authorization: `Bearer ${readFileSync(TOKEN, "utf8").trim()}`, origin: new URL(SERVER).origin },
  });
  if (r.status !== 303) fail(`Couldn't push: server said ${r.status}: ${await r.text()}`);
  // no "day" or "new", so this isn't counted as a Mac
  const c = await fetch(`${SERVER}/v1/check`, { method: "POST", body: JSON.stringify({ version: "0.0.0" }) });
  const offered = c.ok ? JSON.parse((await c.json()).update?.payload ?? "{}").version : undefined;
  if (offered !== version) fail(`Pushed, but the server offers ${offered ?? "nothing"}. Check ${SERVER}`);
  console.log(`Squeeze ${version} is live: every Mac with an older version will be offered it.`);
}

/** The release notes as plain text, short enough for the update window. */
function plain(md) {
  const t = md.replace(/<[^>]+>/g, "").replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1").replace(/^#+\s*/gm, "")
    .replace(/[*_`]{1,2}([^*_`\n]+)[*_`]{1,2}/g, "$1").replace(/^\s*[-*]\s+/gm, "• ").replace(/\n{3,}/g, "\n\n").trim();
  return t.length > 900 ? `${t.slice(0, 900).replace(/\s+\S*$/, "")}…` : t;
}

const [cmd, tag] = process.argv.slice(2);
if (cmd === "keygen") {
  if (existsSync(KEY) || existsSync(TOKEN)) fail(`Keys already exist in ${DIR}. Replacing them would cut off every installed app from updates.`);
  mkdirSync(DIR, { recursive: true, mode: 0o700 });
  const { privateKey } = generateKeyPairSync("ed25519");
  writeFileSync(KEY, privateKey.export({ format: "pem", type: "pkcs8" }), { mode: 0o600, flag: "wx" });
  writeFileSync(TOKEN, randomBytes(24).toString("base64url"), { mode: 0o600, flag: "wx" });
  console.log(`Keys saved in ${DIR}. Back up release-key.pem: without it you can't send updates.\nPublic key: ${publicKey()}`);
} else if (cmd === "public-key") {
  console.log(publicKey());
} else if (cmd === "upload" || cmd === "push") {
  if (!/^v\d+\.\d+\.\d+$/.test(tag ?? "")) fail(`Usage: node release.mjs ${cmd} v1.2.3`);
  const version = tag.slice(1), tmp = mkdtempSync(join(tmpdir(), "squeeze-"));
  try {
    run("gh", "release", "download", tag, "-R", REPO, "-p", "Squeeze.zip", "-D", tmp);
    const zip = join(tmp, "Squeeze.zip"), data = readFileSync(zip);
    run("ditto", "-x", "-k", zip, tmp);
    const app = join(tmp, "Squeeze.app"), plist = join(app, "Contents", "Info.plist");
    run("codesign", "--verify", "--deep", "--strict", app);
    const info = (k) => run("/usr/libexec/PlistBuddy", "-c", `Print :${k}`, plist);
    if (info("CFBundleShortVersionString") !== version) fail(`The app in ${tag} says it is ${info("CFBundleShortVersionString")}.`);
    const payload = JSON.stringify({
      version, minOS: info("LSMinimumSystemVersion"), size: data.length,
      arch: run("lipo", "-archs", join(app, "Contents", "MacOS", "Squeeze")).split(" "),
      url: `https://github.com/${REPO}/releases/download/${tag}/Squeeze.zip`,
      sha256: createHash("sha256").update(data).digest("hex"),
      notes: plain(run("gh", "release", "view", tag, "-R", REPO, "--json", "body", "--jq", ".body")),
    });
    await post({ payload, sig: sign(null, Buffer.from(payload), createPrivateKey(readFileSync(KEY))).toString("base64") });
    if (cmd === "push") await goLive(version);
    else console.log(`Squeeze ${version} is ready. Push it at ${SERVER}`);
  } finally { rmSync(tmp, { recursive: true, force: true }); }
} else fail("Usage: node release.mjs keygen | public-key | upload v1.2.3 | push v1.2.3");
