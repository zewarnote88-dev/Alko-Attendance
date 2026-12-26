// Daily reminder: who did not enter yesterday's attendance data. Sends Web Push to subscribed phones.
// Runs in GitHub Actions (see .github/workflows/notify.yml). Reads the same Supabase "docs" table the app uses.
import { createRequire } from "module";
const require = createRequire(import.meta.url);
const { createClient } = require("@supabase/supabase-js");
const webpush = require("web-push");

const SB_URL = "https://bkusrcbotmboazzhdwxo.supabase.co";
// The secret key (GitHub → Settings → Secrets and variables → Actions → SB_SECRET) reaches the closed "docs" table.
// Until it is added, the old public-key login is used (works only before supabase-security-2-lock.sql is run).
const SB_KEY = process.env.SB_SECRET || "sb_publishable_0LrbeEfUoZLZdArhHPIRZw_ogxJlu9T";
const VAPID_PUBLIC = "BDfsd6KRd4wqVAzJ5D6-FDB4CLIZCTt9N3L-LNoOA2GFz_i_-YhoHjs3_MPu5_t4gUaqvrnisOuL7O0yzhh2JGg";
const ADM = "zewar";
const APP = "https://zewarnote88-dev.github.io/Alko-Attendance/";

if (!process.env.VAPID_PRIVATE) { console.error("Missing secret VAPID_PRIVATE (GitHub → Settings → Secrets and variables → Actions)"); process.exit(1); }
webpush.setVapidDetails("mailto:alko@example.com", VAPID_PUBLIC, process.env.VAPID_PRIVATE);

const p2 = n => String(n).padStart(2, "0");
const iso = d => d.getUTCFullYear() + "-" + p2(d.getUTCMonth() + 1) + "-" + p2(d.getUTCDate());
const addD = (s, n) => { const x = new Date(s + "T00:00:00Z"); x.setUTCDate(x.getUTCDate() + n); return iso(x); };
const dow = s => new Date(s + "T00:00:00Z").getUTCDay();
const weekOf = s => addD(s, -((dow(s) + 1) % 7));            // Saturday of the week
const aKey = d => weekOf(addD(d, 1));                        // arrangement key (Fri→Thu)
// work day runs 08:00→08:00 Baghdad (UTC+3)
const wtoday = () => iso(new Date(Date.now() + 3 * 3600e3 - 8 * 3600e3));
const dm = d => d.slice(8) + "/" + d.slice(5, 7);
const DN = ["یەکشەمب", "دووشەمب", "سێشەمب", "چارشەمب", "پێنجشەمب", "ئەینی", "شەمبی"];

const sb = createClient(SB_URL, SB_KEY, { auth: { persistSession: false, autoRefreshToken: false } });
if (!process.env.SB_SECRET) {
  console.warn("SB_SECRET is not set — add it in GitHub → Settings → Secrets and variables → Actions");
  const { error: ae } = await sb.auth.signInAnonymously();
  if (ae) throw ae;
}
const MODE = process.env.MODE || "daily";
// ===== retention: keep the current month + the 11 before it; change log 6 months =====
async function cleanup(probe) {
  const t = iso(new Date(Date.now() + 3 * 3600e3)), y = +t.slice(0, 4), m = +t.slice(5, 7);
  const ms = back => { const k = (y * 12 + (m - 1) - back), Y = Math.floor(k / 12), M = k % 12 + 1; return Y + "-" + String(M).padStart(2, "0") + "-01"; };
  const keep = ms(11), logKeep = ms(5);
  if (probe) {
    const pth = "tmp/probe-" + Date.now();
    const a = await sb.from("docs").upsert({ path: pth, data: { t: 1 } });
    const b = await sb.from("docs").delete({ count: "exact" }).eq("path", pth);
    console.log("probe write", a.error ? a.error.message : "ok", "delete", b.error ? b.error.message : "ok count=" + b.count);
  }
  for (const [pre, lim] of [["days/", keep], ["weeks/", addD(keep, -7)], ["log/", logKeep]]) {
    const { error, count } = await sb.from("docs").delete({ count: "exact" }).like("path", pre + "%").lt("path", pre + lim);
    console.log("cleanup", pre, "<", lim, error ? "ERROR " + error.message : "deleted " + count);
  }
}
const day = wtoday(), d = MODE === "shift" ? day : addD(day, -1);
const rows = async q => { const { data, error } = await q; if (error) throw error; return data || []; };
const cfg = (await rows(sb.from("docs").select("data").eq("path", "app/config")))[0]?.data || {};
const D = (await rows(sb.from("docs").select("data").eq("path", "days/" + d)))[0]?.data || {};
const A = (await rows(sb.from("docs").select("data").eq("path", "weeks/" + aKey(d))))[0]?.data?.a || {};
const subs = await rows(sb.from("docs").select("path,data").like("path", "push/%"));
console.log("day", d, "subs", subs.length);

const SEC0 = { id: "sabgh", name: "قاعة الصبغ", type: "shift" };
const secs = (cfg.sections || []).filter(x => x && x.id);
const SECS = secs.some(x => x.id === "sabgh") ? secs : [SEC0, ...secs];
const secOf = w => w.sec || "sabgh";
const secById = id => SECS.find(x => x.id === id) || SEC0;
const outside = w => (w.start && d < w.start) || (w.end && d > w.end);
const dayOff = w => { const s = secById(secOf(w)); return s.type === "day" && s.fri !== false && dow(d) === 5; };
const has = (k, w) => D[k] && D[k][w.id] != null && D[k][w.id] !== 0;
// length of a worker's day on a date: his own dated setting (w.hs = [[from, hours], …], set on the workers page), else the usual one
const hrsOn = (w, day, base) => { let h = 0; for (const x of w.hs || []) if (x[0] <= day) h = +x[1]; return h || base; };
const hasData = w => has("pr", w) || (D.abs && D.abs[w.id] > 0) || has("lv", w);
const users = cfg.users || [];

// groups: per section, split by machine when the section's users are bound to machines
const groups = [];
for (const c of SECS) {
  const WS = (cfg.workers || []).filter(w => secOf(w) === c.id && !outside(w) && !dayOff(w));
  if (!WS.length) continue;
  const U = users.filter(u => (u.sec || "sabgh") === c.id && (u.sadm || (u.perms || []).includes("1")));
  const byPl = U.some(u => (u.pls || []).length), G = new Map();
  for (const w of WS) { const g = byPl ? ((A[w.id] || [])[1] || "بێ جه") : ""; if (!G.has(g)) G.set(g, []); G.get(g).push(w); }
  for (const [g, L] of G) {
    const miss = L.filter(w => !hasData(w)).length;
    groups.push({ sec: c, g, n: L.length, miss, resp: U.filter(u => !byPl || !(u.pls || []).length || u.pls.includes(g)).map(u => u.u) });
  }
}
const line = x => `${x.g ? x.sec.name + " · " + x.g : x.sec.name}: ${x.miss === x.n ? "هیچ داتا نەهاتیە داخلکرن" : x.miss + " ژ " + x.n + " کرێکار بێ داتا"}${x.resp.length ? " (" + x.resp.join("، ") + ")" : ""}`;

function scopeOf(u) {
  if (u === ADM) return groups;
  const x = users.find(v => v.u === u); if (!x) return null;
  if (x.sec === "*") return groups;
  const S = groups.filter(g => g.sec.id === (x.sec || "sabgh"));
  if (x.sadm) return S;
  return S.filter(g => g.resp.includes(u));
}

const test = String(process.env.TEST) === "true";
if (MODE === "cleanup") { await cleanup(true); process.exit(0); }
if (MODE === "firecheck") { await fireMode(true); process.exit(0); }
if (MODE === "wcheck") {
  const code = String(process.env.CODE || "").trim(), w = (cfg.workers || []).find(x => String(x.code || "") === code);
  if (!w) { console.log("WCHECK no worker"); process.exit(0); }
  const from = addD(day, -14), docs = await rows(sb.from("docs").select("path,data").gte("path", "days/" + from).lte("path", "days/" + addD(day, 1)));
  for (const r of docs) { const X = r.data || {}, k = w.id; const v = ["abs", "lv", "pr", "ot", "lw"].map(m => X[m] && X[m][k] != null ? m + "=" + X[m][k] : "").filter(Boolean); if (v.length) console.log("WCHECK", r.path.slice(5), v.join(" ")); }
  console.log("WCHECK warns", (w.warns || []).length, "start", w.start || "", "end", w.end || "");
  process.exit(0);
}
if (MODE === "diag") {
  for (const pre of ["app/", "days/", "weeks/", "log/", "bak/", "push/"]) {
    const { data, error, count } = await sb.from("docs").select("path", { count: "exact" }).like("path", pre + "%").order("path", { ascending: false }).limit(5);
    console.log("DIAG", pre, error ? "ERR " + error.message : count, (data || []).map(r => r.path).join(" "));
  }
  console.log("DIAG workers", (cfg.workers || []).length, "users", (cfg.users || []).length, "sections", (cfg.sections || []).length, "locks", JSON.stringify(cfg.locks || []), "opened", JSON.stringify(cfg.opened || []));
  const D2 = (await rows(sb.from("docs").select("data").eq("path", "days/" + day)))[0]?.data || {};
  console.log("DIAG today", day, Object.keys(D2).map(k => k + ":" + Object.keys(D2[k] || {}).length).join(" "));
  const L = await rows(sb.from("docs").select("path,data").like("path", "log/%").order("path", { ascending: false }).limit(8));
  L.forEach(r => console.log("DIAG log", r.path, r.data && r.data.u, r.data && r.data.n, JSON.stringify((r.data && r.data.c || []).slice(0, 3)).slice(0, 300)));
  const B = (await rows(sb.from("docs").select("data").eq("path", "bak/0")))[0]?.data || {};
  const BS = B.S || {};
  console.log("DIAG bak0 at", B.at, "by", B.by, "workers", (BS.workers || []).length, "users", (BS.users || []).length, "sections", JSON.stringify((BS.sections || []).map(x => x.id + ":" + x.name)), "days keys", Object.keys(BS.pr || {}).length);
  console.log("DIAG cfg sections", JSON.stringify((cfg.sections || []).map(x => x.id + ":" + x.name)), "users", JSON.stringify((cfg.users || []).map(u => u.u + "@" + (u.sec || ""))));
  const LL = await rows(sb.from("docs").select("path,data").like("path", "log/%").gte("path", "log/2026-11-24").order("path", { ascending: false }).limit(3000));
  LL.forEach(r => { const c = (r.data && r.data.c) || []; const odd = c.filter(e => ["u", "w-", "lk", "w+"].includes(e.k)); if (odd.length || (r.data && r.data.n > 40)) console.log("DIAG odd", r.path, r.data.u, r.data.n, JSON.stringify(odd.slice(0, 4)).slice(0, 400)); });
  process.exit(0);
}
if (MODE === "daily" && !test) { try { await cleanup(false); } catch (e) { console.error("cleanup failed", e); } }
if (MODE === "shift" && !test) { await shiftMode(); process.exit(0); }
if (MODE === "daily" && !test) { try { await fireMode(); } catch (e) { console.error("fire check failed", e); } }
let sent = 0, gone = 0;
for (const r of subs) {
  const s = r.data || {}; if (!s.sub || !s.u) continue;
  const sc = scopeOf(s.u); if (!sc) { await sb.from("docs").delete().eq("path", r.path); gone++; continue; }
  const bad = sc.filter(g => g.miss);
  let payload;
  if (test) payload = { title: "🔔 تاقیکرن · ALKO", body: "ئاگەهداری ب سەرکەفتی گەهشتنە ڤی مۆبایلی ✅", tag: "alko-test" };
  else if (!bad.length) continue;
  else {
    const mine = s.u !== ADM && !users.find(v => v.u === s.u)?.sadm && users.find(v => v.u === s.u)?.sec !== "*";
    payload = {
      title: mine ? `⚠️ داتایا دوهی نەتەمامە · ${DN[dow(d)]} ${dm(d)}` : `🔔 ${bad.length} کۆم داتا نەتەمامە · ${DN[dow(d)]} ${dm(d)}`,
      body: bad.slice(0, 6).map(line).join("\n") + (bad.length > 6 ? `\n+${bad.length - 6} یێن دی` : ""),
      tag: "alko-" + d
    };
  }
  payload.url = APP;
  try { await webpush.sendNotification(s.sub, JSON.stringify(payload), { TTL: 6 * 3600 }); sent++; }
  catch (e) {
    console.log("fail", s.u, e.statusCode);
    if (e.statusCode === 404 || e.statusCode === 410) { await sb.from("docs").delete().eq("path", r.path); gone++; }
  }
}
console.log("groups", groups.length, "incomplete", groups.filter(g => g.miss).length, "sent", sent, "removed", gone);

// ===== Shift mode: ~1 hour before a shift ends, remind the users the admin marked (⏰) about workers still without data =====
async function shiftMode() {
  const hrs = (Date.now() + 3 * 3600e3 - Date.parse(d + "T00:00:00Z")) / 36e5;
  const ROLES = ["کرێکار", "هۆستا", "مراقب", "هۆستایێ بەشەکی"];
  const roleOf = w => ROLES.includes(w.role) ? w.role : "کرێکار";
  const isK = w => ["کرێکار", "هۆستایێ بەشەکی"].includes(roleOf(w));
  const dayH = (w, c, on = d) => hrsOn(w, on, c.type === "day" ? (+c.h || 8) : (isK(w) ? 8 : 12));
  // hosta and 12h workers switch day <-> night after each leave day of the schedule week (same rule as the app)
  const FLIP = { "سپێدە": "شەڤ", "شەڤ": "سپێدە" }, fixed = p => /[صس][اآ]ج|saj|خ[ەا]?د[ەا]?م[اە]ت|خزم[ەا]ت|service/i.test(p || "");
  const wk = await rows(sb.from("docs").select("path,data").gte("path", "days/" + addD(aKey(d), -1)).lt("path", "days/" + d));
  const swaps = (w, c, on) => roleOf(w) === "هۆستا" || (isK(w) && dayH(w, c, on) === 12);
  const shOf = (w, c, a) => FLIP[a[2]] && !fixed(a[1]) && swaps(w, c, d)
    && wk.filter(r => r.data && r.data.lv && r.data.lv[w.id] && swaps(w, c, r.path.slice(5))).length % 2 ? FLIP[a[2]] : a[2];
  const endOf = (w, c, sh) => c.type === "day" ? 8 + dayH(w, c)
    : sh === "سپێدە" ? 8 + dayH(w, c) : sh === "ئێڤار" ? 16 + dayH(w, c) : sh === "شەڤ" ? 32
    : sh === "شفتی 1" ? 20 : sh === "شفتی 2" ? 32 : null;
  const pend = [];   // workers whose shift ends within the next ~2 hours and still have no data
  for (const w of (cfg.workers || [])) {
    if (outside(w) || dayOff(w) || hasData(w)) continue;
    const c = secById(secOf(w)), a = A[w.id] || ["", "", ""], sh = shOf(w, c, a), end = endOf(w, c, sh);
    if (end == null || end <= hrs || end > hrs + 2) continue;
    pend.push({ w, c, pl: a[1] || "", sh: sh || "", end });
  }
  console.log("shift mode", d, "hrs", hrs.toFixed(2), "pending", pend.length);
  if (!pend.length) return;
  let sent = 0;
  for (const r of subs) {
    const s = r.data || {}; if (!s.sub || !s.u) continue;
    const x = users.find(v => v.u === s.u); if (!x || !x.shn) continue;
    const L = pend.filter(p => (x.sec === "*" || p.c.id === (x.sec || "sabgh")) && (x.sadm || x.sec === "*" || !(x.pls || []).length || x.pls.includes(p.pl)));
    if (!L.length) continue;
    const shs = [...new Set(L.map(p => p.sh || p.c.name))].join("، ");
    const mins = Math.max(0, Math.round((Math.min(...L.map(p => p.end)) - hrs) * 60));
    const payload = {
      title: `⏰ دەوامێ ${shs} د ناڤ ${mins >= 50 && mins <= 75 ? "1 دەمژمێرێ" : mins + " خولەکان"} دا ب دووماهی دهێت`,
      body: `${L.length} کرێکار هێشتا داتا (هاتیە / نەهاتیە / مۆلەت) بۆ نەهاتیە داخلکرن:\n` + L.slice(0, 10).map(p => p.w.name + (p.w.code ? " (" + p.w.code + ")" : "")).join("، ") + (L.length > 10 ? ` +${L.length - 10}` : ""),
      tag: "alko-shift-" + d + "-" + shs, url: APP
    };
    try { await webpush.sendNotification(s.sub, JSON.stringify(payload), { TTL: 3600 }); sent++; }
    catch (e) { console.log("fail", s.u, e.statusCode); if (e.statusCode === 404 || e.statusCode === 410) await sb.from("docs").delete().eq("path", r.path); }
  }
  console.log("sent", sent);
}

// ===== Dismissal alert: a worker signed a warning; in some calendar month after it he was absent 2+ full days =====
// Full day = absence over (day length − 1) hours, not on leave. Sent once per worker + warning + month to the admin,
// the section admins, and the users who entered those absences.
async function fireMode(dry) {
  const ROLES = ["کرێکار", "هۆستا", "مراقب", "هۆستایێ بەشەکی"];
  const isK = w => ["کرێکار", "هۆستایێ بەشەکی"].includes(ROLES.includes(w.role) ? w.role : "کرێکار");
  const dayH = (w, dt) => { const c = secById(secOf(w)); return hrsOn(w, dt, c.type === "day" ? (+c.h || 8) : (isK(w) ? 8 : 12)); };
  const W = (cfg.workers || []).filter(w => w.warns && w.warns.length);
  if (!W.length) { console.log("fire: no warned workers"); return; }
  const last = w => w.warns[w.warns.length - 1];
  const from = W.map(w => last(w).d).sort()[0];
  const docs = await rows(sb.from("docs").select("path,data").gt("path", "days/" + from).lte("path", "days/" + d));
  const DAY = new Map(docs.map(r => [r.path.slice(5), r.data || {}]));
  const note = (await rows(sb.from("docs").select("data").eq("path", "note/fire")))[0]?.data || {};
  const out = [];
  for (const w of W) {
    const a = last(w), M = {};
    for (const [dt, X] of DAY) {
      if (dt <= a.d || (w.start && dt < w.start) || (w.end && dt > w.end)) continue;
      if (X.lv && X.lv[w.id]) continue;
      const h = (X.abs && X.abs[w.id]) || 0;
      if (h > dayH(w, dt) - 1) (M[dt.slice(0, 7)] = M[dt.slice(0, 7)] || []).push({ dt, by: (X.by && X.by[w.id]) || "" });
    }
    if (dry) console.log("fire: worker#" + W.indexOf(w), "warned", a.d, "full-absence days per month", JSON.stringify(Object.fromEntries(Object.entries(M).map(([k, v]) => [k, v.length]))), "sent-before", Object.keys(note).filter(k => k.startsWith(w.id + "|")).length);
    const m = Object.keys(M).sort().find(k => M[k].length >= 2);
    if (!m) continue;
    const key = w.id + "|" + a.d + "|" + m;
    if (note[key]) continue;
    out.push({ w, a, m, L: M[m].sort((x, y) => x.dt < y.dt ? -1 : 1), key });
  }
  console.log("fire: warned", W.length, "new alerts", out.length);
  if (!out.length || dry) return;
  let sent = 0;
  for (const f of out) {
    const sec = secOf(f.w);
    const to = new Set([ADM, f.a.by, ...f.L.map(x => x.by), ...users.filter(u => u.sadm && ((u.sec || "sabgh") === sec || u.sec === "*")).map(u => u.u)].filter(Boolean));
    const payload = {
      title: `⛔ فەسل بکە: ${f.w.name}${f.w.code ? " (" + f.w.code + ")" : ""}`,
      body: `ئاگەهداری ئیمزا کربوو ل ${dm(f.a.d)}، و د مانگا ${+f.m.slice(5)} دا ${f.L.length} ڕۆژ نەهاتیە: ${f.L.map(x => dm(x.dt)).join("، ")}`,
      tag: "alko-fire-" + f.key, url: APP
    };
    for (const r of subs) {
      const s = r.data || {}; if (!s.sub || !to.has(s.u)) continue;
      try { await webpush.sendNotification(s.sub, JSON.stringify(payload), { TTL: 24 * 3600 }); sent++; }
      catch (e) { console.log("fail", e.statusCode); if (e.statusCode === 404 || e.statusCode === 410) await sb.from("docs").delete().eq("path", r.path); }
    }
    note[f.key] = day;
  }
  const { error } = await sb.from("docs").upsert({ path: "note/fire", data: note });
  console.log("fire: sent", sent, error ? "note save ERROR " + error.message : "note saved");
}
