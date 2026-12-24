import { page } from "./page.js";

// What an app may report, and the most one report can add to each total.
const FILES = 100_000;
const USAGE = {
  files_image: FILES, files_video: FILES, files_audio: FILES, files_pdf: FILES,
  failed_image: FILES, failed_video: FILES, failed_audio: FILES, failed_pdf: FILES,
  from_automatic: FILES, from_clipboard: FILES, from_manual: FILES,
  action_convert: FILES, action_crop: FILES, action_downscale: FILES, action_fit: FILES,
  action_remove_bg: FILES, action_speed: FILES, action_mute: FILES, action_extract_audio: FILES, action_aggressive: FILES,
  saved_kb: 100_000_000,
};
const MAX_BODY = 32_768;
const MAX_REPORT = 4096;
const json = (body, status = 200, cache = "no-store") =>
  Response.json(body, { status, headers: { "cache-control": cache } });

const isoDay = (d) => d.toISOString().slice(0, 10);

export function isoWeek(date) {
  const d = new Date(Date.UTC(date.getUTCFullYear(), date.getUTCMonth(), date.getUTCDate()));
  d.setUTCDate(d.getUTCDate() + 4 - (d.getUTCDay() || 7)); // the week's Thursday decides its year
  const start = Date.UTC(d.getUTCFullYear(), 0, 1);
  const week = Math.ceil(((d - start) / 86_400_000 + 1) / 7);
  return `${d.getUTCFullYear()}-W${String(week).padStart(2, "0")}`;
}

/** Reads at most `max` bytes, so a huge upload is dropped instead of buffered. */
async function readBody(request, max = MAX_BODY) {
  const chunks = [];
  let size = 0;
  for await (const chunk of request.body ?? []) {
    size += chunk.byteLength;
    if (size > max) return null;
    chunks.push(chunk);
  }
  return new Blob(chunks).text();
}

async function isAdmin(request, env) {
  const [scheme, value = ""] = (request.headers.get("authorization") ?? "").split(" ");
  let secret = "";
  if (scheme === "Bearer") secret = value;
  if (scheme === "Basic") {
    try { secret = atob(value).split(":").slice(1).join(":"); } catch { /* treated as wrong */ }
  }
  if (!secret || !env.ADMIN_TOKEN) return false;
  const hash = (s) => crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  const [a, b] = await Promise.all([hash(secret), hash(env.ADMIN_TOKEN)]);
  return crypto.subtle.timingSafeEqual(a, b);
}

const bytes = (b64) => Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));

async function validSignature(publicKey, payload, sig) {
  try {
    const key = await crypto.subtle.importKey("raw", bytes(publicKey), { name: "Ed25519" }, false, ["verify"]);
    return await crypto.subtle.verify("Ed25519", key, bytes(sig), new TextEncoder().encode(payload));
  } catch {
    return false;
  }
}

/** Turns one report into the totals it adds to. Anything unexpected is ignored. */
export function tally(report, now) {
  const rows = [];
  const day = report.day === true;
  if (report.new === true) rows.push(["new", "all", 1]);
  if (day) {
    rows.push(["active_day", "all", 1]);
    rows.push(["version", report.version, 1]);
    if (/^\d{2}$/.test(report.os)) rows.push(["os", report.os, 1]);
    if (report.arch === "arm64" || report.arch === "x86_64") rows.push(["arch", report.arch, 1]);
  }
  if (report.week === true) rows.push(["active_week", isoWeek(now), 1]);
  if (report.month === true) rows.push(["active_month", isoDay(now).slice(0, 7), 1]);
  if (report.usage && typeof report.usage === "object") {
    if (day) rows.push(["sharing", "all", 1]);
    for (const [key, max] of Object.entries(USAGE)) {
      const n = report.usage[key];
      if (Number.isInteger(n) && n > 0) rows.push(["usage", key, Math.min(n, max)]);
    }
  }
  return rows;
}

/** Every copy of Squeeze asks this a few times a day: count it, and answer with the live update. */
async function check(request, env) {
  const ip = request.headers.get("cf-connecting-ip") ?? "local"; // used for the limit, never stored
  if (!(await env.LIMIT.limit({ key: ip })).success) return json({ error: "slow down" }, 429);
  const text = await readBody(request, MAX_REPORT);
  if (text === null) return json({ error: "too large" }, 413);
  let report;
  try { report = JSON.parse(text); } catch { return json({ error: "bad request" }, 400); }
  if (!report || !/^\d{1,3}\.\d{1,3}\.\d{1,3}$/.test(report.version)) return json({ error: "bad request" }, 400);

  const now = new Date();
  const add = env.DB.prepare(
    "INSERT INTO counts (day, metric, key, n) VALUES (?1, ?2, ?3, ?4) ON CONFLICT DO UPDATE SET n = n + ?4");
  const results = await env.DB.batch([
    env.DB.prepare("SELECT payload, sig FROM releases WHERE live = 1"),
    ...tally(report, now).map(([metric, key, n]) => add.bind(isoDay(now), metric, key, n)),
  ]);
  return json({ update: results[0].results[0] ?? null });
}

/** From release.mjs. The release waits on the page until it's pushed. */
async function upload(request, env) {
  const text = await readBody(request);
  if (text === null) return json({ error: "too large" }, 413);
  let body, version;
  try {
    body = JSON.parse(text);
    version = JSON.parse(body.payload).version;
  } catch { return json({ error: "bad request" }, 400); }
  if (!/^\d+\.\d+\.\d+$/.test(version) || typeof body.sig !== "string") return json({ error: "bad request" }, 400);
  if (!(await validSignature(env.RELEASE_PUBLIC_KEY, body.payload, body.sig))) {
    return json({ error: "the signature doesn't match the release key" }, 400);
  }
  // Uploading a version again replaces it, and it has to be pushed again.
  await env.DB.prepare("INSERT OR REPLACE INTO releases (version, payload, sig, uploaded_at) VALUES (?, ?, ?, ?)")
    .bind(version, body.payload, body.sig, new Date().toISOString()).run();
  return json({ ok: true, version });
}

/** The page's buttons. */
async function change(request, env, url) {
  // Browsers attach the saved sign-in to requests from any site, so only accept our own page's.
  if (request.headers.get("origin") !== url.origin) return json({ error: "wrong origin" }, 403);
  const form = new URLSearchParams((await readBody(request)) ?? "");
  const stop = env.DB.prepare("UPDATE releases SET live = 0");
  if (form.get("action") === "stop") {
    await stop.run();
  } else if (form.get("action") === "push") {
    const version = form.get("version") ?? "";
    const found = await env.DB.prepare("SELECT 1 FROM releases WHERE version = ?").bind(version).first();
    if (!found) return json({ error: "no such release" }, 404);
    await env.DB.batch([
      stop,
      env.DB.prepare("UPDATE releases SET live = 1, pushed_at = ? WHERE version = ?").bind(new Date().toISOString(), version),
    ]);
  } else return json({ error: "bad request" }, 400);
  return new Response(null, { status: 303, headers: { location: "/", "cache-control": "no-store" } });
}

async function showPage(env, url) {
  const span = url.searchParams.get("days") === "90" ? 90 : 30;
  const now = new Date();
  const days = Array.from({ length: span }, (_, i) => isoDay(new Date(now - (span - 1 - i) * 86_400_000)));
  const [counts, totals, releases] = await env.DB.batch([
    env.DB.prepare("SELECT day, metric, key, n FROM counts WHERE day >= ?").bind(days[0]),
    env.DB.prepare(
      `SELECT metric, SUM(n) AS n FROM counts
       WHERE metric = 'new' OR (metric = 'active_week' AND key = ?) OR (metric = 'active_month' AND key = ?)
       GROUP BY metric`).bind(isoWeek(now), isoDay(now).slice(0, 7)),
    env.DB.prepare("SELECT version, payload, live, uploaded_at, pushed_at FROM releases"),
  ]);
  const html = page({
    days, span, rows: counts.results, releases: releases.results,
    totals: Object.fromEntries(totals.results.map((r) => [r.metric, r.n])),
  });
  return new Response(html, { headers: {
    "content-type": "text/html; charset=utf-8",
    "cache-control": "no-store",
    "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'",
    "referrer-policy": "same-origin",
    "x-content-type-options": "nosniff",
    "strict-transport-security": "max-age=31536000",
  } });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.protocol === "http:" && !["localhost", "127.0.0.1"].includes(url.hostname)) {
      url.protocol = "https:"; // never ask for the password on an unencrypted page
      return Response.redirect(url.href, 301);
    }
    const route = `${request.method} ${url.pathname}`;
    try {
      if (route === "POST /v1/check") return await check(request, env);
      if (!["GET /", "POST /", "POST /v1/release"].includes(route)) return json({ error: "not found" }, 404);
      if (!(await isAdmin(request, env))) {
        return new Response("Sign in with any name and your admin password.", {
          status: 401,
          headers: { "www-authenticate": 'Basic realm="Squeeze", charset="UTF-8"', "cache-control": "no-store", "strict-transport-security": "max-age=31536000" },
        });
      }
      if (route === "GET /") return await showPage(env, url);
      if (route === "POST /") return await change(request, env, url);
      return await upload(request, env);
    } catch (e) {
      console.error(JSON.stringify({ message: "request failed", route, error: String(e) }));
      return json({ error: "server error" }, 500);
    }
  },
};
