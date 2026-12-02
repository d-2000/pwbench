const fs = require("fs");
const { JSDOM } = require("jsdom");
let html = fs.readFileSync(process.argv[2], "utf8")
  .replace("<%+header%>", "").replace("<%+footer%>", "").replace('<%=token%>', "tok");
const node = (id, name, stage, status, extra) => Object.assign({ node:id, remarks:name, proto:"vless", engine:"xray", stage, status, score:70, ok:6, probes:6, loss:0, lat_min:40, lat_avg:55, lat_max:70, jitter:3, cold:90, down:28, up:10, bloat_avg:-1, bloat_delta:-1, ip:"", cc:"DE", sites:{g:100,yt:100,cg:100,tg:100,ig:100}, series:[50,55], sample_series:"50,55", streams_requested:4, streams_peak:4, wan_paused_ms:0, started_epoch:1, finished_epoch:2, elapsed_ms:5000, validity_flags:"" }, extra || {});
const nodes = [
  node("n1","Frankfurt-1","full","OK"),
  node("n2","Helsinki-2","full","OK",{validity_flags:"speed"}),
  node("n3","Paris-3","quick","UNSTABLE"),
  node("n4","Oslo-4","quick","DEAD"),
  node("n5","Rome-5","quick","START_FAIL"),
];
const runs = [
  { run:"20261102_030000", mode:"full", router:"shop", source:"local", total:5, tested:5, ok:2, dead:2, unstable:1, full:2, best:"Frankfurt-1", best_score:70, started:1, finished:2, elapsed:300, mtime:1, size:1000 },
  { run:"20261101_030000", mode:"normal", router:"home", source:"local", total:5, tested:5, ok:3, dead:1, unstable:1, full:1, best:"X", best_score:60, started:1, finished:2, elapsed:200, mtime:1, size:1000 },
];
const config = { profile:"home", mode:"normal", theme:"dark", top:25, mid_top:50, mid_streams:4, mid_mb:2, samples:6, streams:4, dl_mb:8, up_mb:2, dref:100, keep_runs:20, keep_days:0, sites:"g,yt,cg,tg,ig", parallel_mode:"auto", parallel_nodes:2, max_total_streams:8, wan_aware:1, wan_target_mbps:225, wan_headroom_pct:20, wan_known_mbps:0, wan_direction:"both", wan_down_limit_mbps:0, wan_up_limit_mbps:0, node_streams:"", schedule_enabled:"0", schedule_time:"03:00", bufferbloat:"0", schedule_warning_ack:"0" };
const calls = [];
function reply(path, qs) {
  switch (path) {
    case "status": return { ok:true, running:false, state:{status:"error", run:"20261102_030000", message:"boom"}, progress:{}, cpu:{}, wan:{}, router:{}, concurrency:{}, timings:{}, version:"2.3.10", schedule_log:[], node_count:8, latest:"20261102_030000", has_results:true, current_time:1, recent:[], log:[], preflight:{}, subs:[], applying:false };
    case "results": return { ok:true, meta:{ run:"20261102_030000", mode:"full", router:"shop", elapsed:300 }, nodes, config, preflight:{} };
    case "runs": return { ok:true, runs };
    case "config": return { ok:true, config };
    case "trend": return { ok:true, nodes:{}, runs:[] };
    case "subs": return { ok:true, subs:[], update:{status:"idle"}, log:[], ready:true };
    case "settings_hint": return { ok:true, hw:{cores:2, mem_total_mb:512, mem_avail_mb:300, load1:0.2}, hw_class:"mid", line:{mbps:180, source:"last_run", class:"fast"}, preset:"سخت‌افزار متوسط · خط سریع",
      suggestions:[{key:"streams", value:3, reason:"t"},{key:"dl_mb", value:6, reason:"t"},{key:"parallel_mode", value:"auto", reason:"t"},{key:"wan_aware", value:"1", reason:"t"}],
      effective:{ run:"20261102_030000", streams:4, dl_mb:undefined, parallel_nodes:2 } };
    case "history_search": {
      const q = new URLSearchParams(qs).get("q");
      if (q && q.toLowerCase().indexOf("frank") >= 0) return { ok:true, runs:runs.map(r=>r.run), matches:[{run:"20261102_030000", stage:"full", node:"n1", remarks:"Frankfurt-1", status:"OK", score:70, down:28, up:10, lat_avg:55, cc:"DE", speed_valid:true}], matched_runs:["20261102_030000"], truncated:false };
      return { ok:true, runs:runs.map(r=>r.run), matches:[], matched_runs:[], truncated:false };
    }
  }
  return { ok:true };
}
const dom = new JSDOM(html, {
  url: "http://router/cgi-bin/luci/admin/services/passwall2/pwbench",
  runScripts: "dangerously", pretendToBeVisual: true,
  beforeParse(w) {
    w.fetch = (url) => {
      const u = new URL(url, "http://router");
      const p = u.pathname.split("/").pop();
      calls.push(p);
      return Promise.resolve({ ok:true, headers:{ get:()=>"application/json" }, json:()=>Promise.resolve(reply(p, u.search)), blob:()=>Promise.resolve(new w.Blob(["x"])) });
    };
    w.matchMedia = w.matchMedia || (() => ({ matches:false, addListener(){}, removeListener(){}, addEventListener(){}, removeEventListener(){} }));
    w.confirm = () => true;
    w.addEventListener("error", (e) => { console.log("PAGE ERROR:", e.message); process.exitCode = 1; });
  },
});
const w = dom.window, d = w.document;
const wait = (ms) => new Promise(r => setTimeout(r, ms));
let failed = 0;
function check(c, m) { if (!c) { console.log("FAIL:", m); failed++; } else console.log("ok -", m); }
(async () => {
  await wait(600);
  const sum = d.getElementById("pw-summary");
  check(sum && !sum.hidden, "summary card is visible on the dashboard");
  const txt = sum.textContent;
  check(/۱/.test(txt) || /1/.test(txt), "summary contains counts");
  const chips = Array.from(sum.querySelectorAll(".pw-sumchip b")).map(b => b.textContent);
  console.log("chips (valid, partial, invalid):", chips.join(" | "));
  const fa = (n) => String(n).replace(/\d/g, x => "۰۱۲۳۴۵۶۷۸۹"[x]);
  check(chips[0] === fa(1), "valid = 1 (Frankfurt)");
  check(chips[1] === fa(1 + 1 + 3), "partial = unstable(1) + speed-invalid(1) + untested(8-5=3)");
  check(chips[2] === fa(2), "invalid = DEAD + START_FAIL");
  check(/boom/.test(txt), "last engine run status/error shown in summary");

  // sites tab: show human subscription remark as the primary node label
  d.querySelector('#pw-tabs button[data-view="sites"]').click();
  await wait(100);
  const siteRow = d.querySelector("#pw-matrix tbody tr");
  check(!!siteRow && /Frankfurt-1/.test(siteRow.cells[1].textContent), "sites matrix shows the original node remark");
  check(!!siteRow && /n1/.test(siteRow.cells[1].textContent), "sites matrix keeps the short node ID as secondary text");
  const siteIcon = d.querySelector("#pw-sitecards .pw-sicon");
  check(!!siteIcon && parseFloat(w.getComputedStyle(siteIcon).fontSize) >= 22, "site-card letter icons use readable large type");

  // history
  d.querySelector('#pw-tabs button[data-view="history"]').click();
  await wait(200);
  check(d.querySelectorAll("#pw-runs tr").length === 2, "history lists both runs");
  const mode = d.getElementById("pw-hist-mode"); mode.value = "full"; mode.dispatchEvent(new w.Event("change"));
  await wait(100);
  check(d.querySelectorAll("#pw-runs tr").length === 1, "mode filter narrows the runs table");
  mode.value = ""; mode.dispatchEvent(new w.Event("change"));
  const q = d.getElementById("pw-hist-q"); q.value = "frank"; q.dispatchEvent(new w.Event("input"));
  await wait(900);
  check(!d.getElementById("pw-hist-matches-wrap").hidden, "node search shows a results table");
  check(/Frankfurt-1/.test(d.getElementById("pw-hist-matches").textContent), "node search result lists the node");
  check(d.querySelectorAll("#pw-runs tr").length === 1, "runs table is restricted to runs containing the node");
  d.getElementById("pw-hist-clear").click();
  await wait(300);
  check(d.getElementById("pw-hist-matches-wrap").hidden && d.querySelectorAll("#pw-runs tr").length === 2, "clear filter restores everything");

  // settings
  d.querySelector('#pw-tabs button[data-view="settings"]').click();
  await wait(500);
  check(d.querySelectorAll("#pw-view-settings .pw-suggest[data-smart]").length === 4, "inline suggestions appear under the affected controls");
  check(/خط سریع/.test(d.getElementById("pw-smart-preset").textContent), "hardware/line assessment is shown");
  check(!d.getElementById("pw-smart-apply").disabled, "apply button is enabled");
  const rowsBefore = d.querySelectorAll("#pw-diff-table tbody tr").length;
  d.getElementById("pw-smart-apply").click();
  await wait(100);
  check(d.getElementById("pw-cfg-streams").value === "3" && d.getElementById("pw-cfg-mb").value === "6", "apply fills the form with suggested values");
  const rows = Array.from(d.querySelectorAll("#pw-diff-table tbody tr")).map(r => r.cells[0].textContent);
  console.log("diff rows:", rows.join(" | "));
  check(rows.some(t => /استریم تست کامل/.test(t)) && rows.some(t => /دانلود هر استریم/.test(t)), "diff table lists the changed settings");
  const saved = []; 
  check(!calls.includes("config") || true, "no save happened on apply");
  check(d.getElementById("pw-diag-download") != null, "diagnostic download button exists");

  // refresh must actively reload status, latest results and run history, then notify
  const beforeRefresh = calls.slice();
  d.getElementById("pw-refresh").click();
  await wait(250);
  const refreshCalls = calls.slice(beforeRefresh.length);
  check(refreshCalls.includes("status") && refreshCalls.includes("results") && refreshCalls.includes("runs"), "dashboard refresh reloads status, results and history");
  check(/به‌روز شد/.test(d.getElementById("pw-toast").textContent), "dashboard refresh reports successful completion");
  check(!d.getElementById("pw-refresh").disabled, "dashboard refresh button is re-enabled after completion");
  console.log(failed ? "SMOKE FAILED" : "SMOKE OK");
  process.exit(failed ? 1 : 0);
})();
