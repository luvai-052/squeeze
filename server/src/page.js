const esc = (s) => String(s).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
const num = (n) => n.toLocaleString("en-GB");
const date = (d) => new Date(d).toLocaleDateString("en-GB", { day: "numeric", month: "short", timeZone: "UTC" });

function size(kb) {
  for (const [unit, f] of [["TB", 1e9], ["GB", 1e6], ["MB", 1e3]]) if (kb >= f) return `${(kb / f).toFixed(1)} ${unit}`;
  return `${num(kb)} KB`;
}

const LABELS = {
  files_image: "Images", files_video: "Videos", files_audio: "Audio", files_pdf: "PDFs",
  failed_image: "Images", failed_video: "Videos", failed_audio: "Audio", failed_pdf: "PDFs",
  from_automatic: "Watched folders", from_clipboard: "Clipboard", from_manual: "Dropped or picked",
  action_convert: "Convert", action_crop: "Crop", action_downscale: "Downscale", action_fit: "Fit under a size",
  action_remove_bg: "Remove background", action_speed: "Change speed", action_mute: "Mute", action_aggressive: "Aggressive", action_extract_audio: "Extract audio",
};

/** Columns per day. Hover any day for its number; the table below has them all. */
function columns(days, values) {
  const W = 720, H = 180, top = 16, base = H - 22, left = 34;
  const peak = Math.max(4, ...values);
  const step = [1, 2, 5, 10, 20, 50, 100, 200, 500, 1e3, 2e3, 5e3, 1e4, 2e4, 5e4, 1e5, 1e6].find((s) => peak / s <= 4) ?? peak;
  const max = Math.ceil(peak / step) * step;
  const band = (W - left) / days.length;
  const w = Math.min(24, band - 2);
  const y = (v) => base - (v / max) * (base - top);
  let out = "";
  for (let v = 0; v <= max; v += step) {
    out += `<line class="grid" x1="${left}" x2="${W}" y1="${y(v)}" y2="${y(v)}"/><text x="${left - 6}" y="${y(v) + 4}" text-anchor="end">${num(v)}</text>`;
  }
  const every = Math.ceil(days.length / 6);
  days.forEach((d, i) => {
    const x = left + i * band, bx = x + (band - w) / 2, v = values[i], h = base - y(v), r = Math.min(4, w / 2, h);
    out += `<g class="col"><title>${date(d)}: ${num(v)}</title><rect class="hit" x="${x}" y="${top}" width="${band}" height="${base - top}"/>`;
    if (v > 0) out += `<path class="bar" d="M${bx},${base}v${-(h - r)}q0,${-r} ${r},${-r}h${w - 2 * r}q${r},0 ${r},${r}v${h - r}z"/>`;
    out += "</g>";
    if ((days.length - 1 - i) % every === 0) out += `<text x="${x + band / 2}" y="${H - 4}" text-anchor="${i === days.length - 1 ? "end" : "middle"}">${date(d)}</text>`;
  });
  return `<svg viewBox="0 0 ${W} ${H}" role="img" aria-label="Active Macs per day">${out}</svg>`;
}

function list(title, entries, empty = "Nothing yet") {
  const max = Math.max(1, ...entries.map((e) => e[1]));
  const rows = entries.map(([k, n]) =>
    `<tr><th scope="row">${esc(k)}</th><td class="track"><span style="width:${(n / max) * 100}%"></span></td><td class="n">${num(n)}</td></tr>`);
  return `<section><h2>${title}</h2>${rows.length ? `<table>${rows.join("")}</table>` : `<p>${empty}</p>`}</section>`;
}

const when = (d) => new Date(d).toLocaleString("en-GB", { day: "numeric", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit", timeZone: "UTC" }) + " UTC";
const newer = (a, b) => {
  const x = a.split(".").map(Number), y = b.split(".").map(Number);
  return x[0] - y[0] || x[1] - y[1] || x[2] - y[2];
};

const button = (action, version, label, style = "") =>
  `<form method="post" action="/"><input type="hidden" name="version" value="${esc(version)}"><button name="action" value="${action}" class="${style}">${esc(label)}</button></form>`;

/** A second click before anything reaches people's Macs, without needing JavaScript. */
const ask = (label, text, inner) =>
  `<details class="ask"><summary>${esc(label)}</summary><div><p>${esc(text)}</p>${inner}</div></details>`;

export function page({ days, span, rows, totals, releases: uploaded }) {
  const byDay = (metric) => days.map((d) => rows.find((r) => r.day === d && r.metric === metric)?.n ?? 0);
  const sum = (metric) => {
    const m = new Map();
    for (const r of rows) if (r.metric === metric) m.set(r.key, (m.get(r.key) ?? 0) + r.n);
    return m;
  };
  const usage = sum("usage");
  const group = (prefix) => [...usage].filter(([k]) => k.startsWith(prefix)).map(([k, n]) => [LABELS[k] ?? k, n]).sort((a, b) => b[1] - a[1]);
  const active = byDay("active_day"), fresh = byDay("new"), sharing = byDay("sharing");
  // Versions and macOS come from the newest day with data: summing days would count one Mac many times
  const last = days.findLast((_, i) => active[i] > 0);
  const lastDay = (metric, name) => rows.filter((r) => r.day === last && r.metric === metric).map((r) => [name(r.key), r.n]).sort((a, b) => b[1] - a[1]);
  const on = last ? ` on ${date(last)}` : "";
  const share = last ? `${sharing[days.indexOf(last)]} of ${active[days.indexOf(last)]} active Macs shared usage${on}.` : "";
  const tile = (label, n) => `<div><dt>${label}</dt><dd>${num(n ?? 0)}</dd></div>`;


  const releases = uploaded.map((r) => ({ ...r, info: JSON.parse(r.payload) })).sort((a, b) => newer(b.version, a.version));
  const live = releases.find((r) => r.live);
  const notes = (r) => `<details><summary>What people will read</summary><pre>${esc(r.info.notes || "No notes")}</pre></details>`;
  const mb = (r) => `${(r.info.size / 1e6).toFixed(1)} MB`;

  const status = live
    ? `<section class="live"><h2>Squeeze ${esc(live.version)} is being offered</h2>
       <p>Pushed ${when(live.pushed_at)}. Macs with an older version find it within about 5 hours, or shortly after Squeeze is opened.</p>${notes(live)}
       ${ask("Stop offering it…", "Macs that haven't updated yet won't be offered it. Macs that already have it keep it: to fix a bad version, push a newer one.", button("stop", live.version, `Stop offering ${live.version}`, "stop"))}</section>`
    : `<section><h2>No update is being offered</h2><p>Push a release below to offer it to everyone.</p></section>`;

  const others = releases.filter((r) => !r.live).map((r) => {
    const old = live && newer(r.version, live.version) < 0;
    return `<li><div><h3>${esc(r.version)}</h3><p>${mb(r)}, uploaded ${when(r.uploaded_at)}${r.pushed_at ? ". Offered before" : ""}</p></div>${notes(r)}
      ${ask("Push to everyone…", old
        ? `This is older than ${live.version}. Macs already on ${live.version} stay there, and it would be offered instead of ${live.version} to the rest.`
        : `Every Mac with an older version of Squeeze will be offered ${r.version}.`, button("push", r.version, `Push ${r.version} to everyone`))}</li>`;
  });

  return `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Squeeze</title><style>
:root{color-scheme:light dark;--bg:#f4f6f5;--card:#fff;--ink:#17201c;--soft:#5b6761;--line:#dde3e0;--brand:#127a5a;--on:#fff;--tint:#e6f4ee;--stop:#b3261e;--mark:#257de0;--wash:#edf1ef}
@media(prefers-color-scheme:dark){:root{--bg:#101412;--card:#191e1c;--ink:#e9efec;--soft:#9daaa4;--line:#2d3532;--brand:#4cc79c;--on:#08130e;--tint:#16302a;--stop:#ff8a80;--mark:#338ced;--wash:#262d2a}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--ink);font:16px/1.5 -apple-system,system-ui,sans-serif}
main{max-width:860px;margin:0 auto;padding:40px 20px 64px}h1{font-size:26px;margin:0}h2,h3{font-size:17px;margin:0;line-height:1.3}
header{display:flex;flex-wrap:wrap;gap:8px 24px;align-items:baseline;justify-content:space-between;margin-bottom:8px}
a{color:var(--ink);text-underline-offset:3px}nav{display:flex;gap:16px}nav [aria-current]{font-weight:600;text-decoration:none}
p{margin:4px 0 0;color:var(--soft);text-wrap:pretty}section,li{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:20px;min-width:0}
section{margin-top:16px}.live{background:var(--tint);border-color:var(--brand)}ul{list-style:none;margin:12px 0 0;padding:0;display:grid;gap:12px}h2.list{margin-top:28px}
details{margin-top:12px}summary{cursor:pointer;width:fit-content;color:var(--soft);font-size:14px}pre{white-space:pre-wrap;font-family:inherit;font-size:14px;margin:8px 0 0}
.ask summary{color:var(--ink);font-size:15px;font-weight:600;padding:9px 14px;border:1px solid var(--line);border-radius:8px;background:var(--card);list-style:none}
.ask summary::-webkit-details-marker{display:none}.ask form{margin-top:12px}
button{font:inherit;font-weight:600;min-height:44px;padding:8px 18px;border:0;border-radius:8px;background:var(--brand);color:var(--on);cursor:pointer}
button.stop{background:none;border:1px solid var(--stop);color:var(--stop)}:focus-visible{outline:2px solid var(--brand);outline-offset:3px}
dl{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:20px;margin:0}dt{color:var(--soft);font-size:14px}dd{margin:0;font-size:28px;font-weight:600}
.two{display:grid;grid-template-columns:repeat(auto-fit,minmax(300px,1fr));gap:0 16px}
svg{display:block;width:100%;height:auto;margin-top:12px}svg text{fill:var(--soft);font-size:11px;font-variant-numeric:tabular-nums}
.grid{stroke:var(--line)}.hit{fill:transparent}.bar{fill:var(--mark)}.track span{background:var(--mark)}.col:hover .hit{fill:var(--wash)}
table{width:100%;border-collapse:collapse;font-size:15px;margin-top:10px}th{font-weight:400;text-align:left;padding:5px 12px 5px 0;white-space:nowrap}
.n{text-align:right;font-variant-numeric:tabular-nums;padding-left:12px}.track{width:50%}.track span{display:block;height:10px;border-radius:0 4px 4px 0;min-width:2px}thead th{color:var(--soft)}
</style></head><body><main>
<header><h1>Squeeze</h1><nav aria-label="Period">${[30, 90].map((d) => `<a href="/?days=${d}"${d === span ? ' aria-current="page"' : ""}>${d} days</a>`).join("")}</nav></header>
<section><dl>${tile("Active today", active.at(-1))}${tile("Active this week", totals.active_week)}${tile("Active this month", totals.active_month)}${tile("Macs counted so far", totals.new)}</dl></section>
${status}
<h2 class="list">${live ? "Other releases" : "Releases"}</h2>${others.length ? `<ul>${others.join("")}</ul>` : `<p>${live ? "Nothing else is uploaded." : "Nothing is uploaded yet."} New releases show up here once they're signed and uploaded.</p>`}
<section><h2>Active Macs per day</h2>${columns(days, active)}
<details><summary>Show as a table</summary><table><thead><tr><th>Day</th><th class="n">Active</th><th class="n">New</th></tr></thead>${days.map((d, i) => `<tr><th scope="row">${date(d)}</th><td class="n">${num(active[i])}</td><td class="n">${num(fresh[i])}</td></tr>`).reverse().join("")}</table></details></section>
<div class="two">${list(`Versions${on}`, lastDay("version", (k) => k))}${list(`macOS${on}`, lastDay("os", (k) => `macOS ${k}`))}</div>
<section><h2>Usage, last ${span} days</h2><p>Only from people who chose to share it. ${share} Space saved: ${size(usage.get("saved_kb") ?? 0)}.</p></section>
<div class="two">${list("Files compressed", group("files_"))}${list("Where files came from", group("from_"))}${list("Extra actions used", group("action_"))}${list("Failed files", group("failed_"), "None")}</div>
</main></body></html>`;
}
