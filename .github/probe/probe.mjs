// Read-only UI probe: opens the live app code against the real database and prints COUNTS only (no names).
import { chromium } from "playwright";
const b = await chromium.launch();
const pg = await b.newPage({ viewport: { width: 390, height: 844 } });
const errs = [];
pg.on("pageerror", e => errs.push("pageerror " + e.message));
pg.on("console", m => { if (m.type() === "error") errs.push("console " + m.text().slice(0, 200)); });
await pg.goto("http://127.0.0.1:8080/index.html");
await pg.waitForFunction(() => typeof READY !== "undefined" && READY, null, { timeout: 60000 }).catch(e => errs.push("READY timeout"));
const r = await pg.evaluate(() => {
  const out = { ready: READY, cached: CACHED, workers: S.workers.length, users: S.users.length, sections: (S.sections || []).length,
    days: Object.keys(S.pr).length + "pr/" + Object.keys(S.abs).length + "abs/" + Object.keys(S.lv).length + "lv", asg: Object.keys(S.asg).length,
    loadedFrom: DB && DB.loadedFrom ? DB.loadedFrom() : null, wtoday: wtoday() };
  ME = { u: "zewar", admin: true }; enter();
  out.cur = curP();
  $("t1").click(); out.dailyRows = document.querySelectorAll("#dl tr").length; out.dailyText = (document.querySelector("#dl tr td") || {}).className || "";
  $("t5").click(); out.sumRows = document.querySelectorAll("#stt tr").length;
  $("t6").click(); out.xRows = document.querySelectorAll("#xb tr").length;
  $("t2").click(); out.mRows = document.querySelectorAll("#mt tr").length;
  out.msg = (document.getElementById("msg") || {}).textContent || "";
  return out;
});
console.log("PROBE", JSON.stringify(r));
console.log("PROBE errors", JSON.stringify(errs.slice(0, 10)));
await b.close();
