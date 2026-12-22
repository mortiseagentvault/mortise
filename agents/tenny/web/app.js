"use strict";
// Tenny's page: every value comes from /api/v1 and is written with textContent, never as HTML.

const API = "/api/v1";
const $ = (id) => document.getElementById(id);

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined) e.textContent = text;
  return e;
}

function link(href, text) {
  const a = el("a", null, text);
  a.href = href;
  a.rel = "noopener";
  return a;
}

async function get(path) {
  const r = await fetch(API + path, { headers: { accept: "application/json" } });
  const body = await r.json().catch(() => ({}));
  if (!r.ok) {
    const e = new Error(body.error || "the server answered " + r.status);
    e.status = r.status;
    throw e;
  }
  return body;
}

const num = (n) => Number(n).toLocaleString("en-US");

function eth(wei, places) {
  const w = BigInt(wei);
  const unit = 10n ** 18n;
  const scale = 10n ** BigInt(places);
  const v = (w * scale + unit / 2n) / unit;
  const whole = v / scale;
  const frac = (v % scale).toString().padStart(places, "0");
  return whole.toString() + "." + frac + " ETH";
}

function utc(sec) {
  const d = new Date(sec * 1000);
  const months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
  const hm = String(d.getUTCHours()).padStart(2, "0") + ":" + String(d.getUTCMinutes()).padStart(2, "0");
  return d.getUTCDate() + " " + months[d.getUTCMonth()] + " " + d.getUTCFullYear() + ", " + hm + " UTC";
}

function dayLabel(day) {
  const [y, m, d] = day.split("-").map(Number);
  return utc(Date.UTC(y, m - 1, d) / 1000).split(",")[0] + ", UTC";
}

// Links an answer may show: this page, the docs and the explorer. The server checks them too.
const LINK_HOSTS = new Set(["tenny.mortiseagentvault.xyz", "docs.mortiseagentvault.xyz", "robinhoodchain.blockscout.com", location.host]);

function safeLink(u) {
  try {
    const p = new URL(u);
    return p.protocol === "https:" && LINK_HOSTS.has(p.host) && !p.username && !p.password ? p : null;
  } catch {
    return null;
  }
}

const SIGNAL = ["No alert", "Level 1 alert", "Level 2 alert", "Level 3 alert"];
const TEST_STATUS = { sealed: "Sealed", "sealed-by-other": "Sealed by another sender", open: "Open", missed: "Missed", reverted: "Failed" };

function showStatus(s) {
  const b = s.bellwether;
  $("s-signal").textContent = String(s.bellwetherSignal);
  $("s-signal-d").textContent = SIGNAL[s.bellwetherSignal] || "";
  $("s-rung").textContent = b.highestFallenBits + " bits";
  $("s-rung-d").textContent = "largest discrete logarithm revealed";
  $("s-tests").textContent = num(b.speedTestCount);
  $("s-pot").textContent = eth(b.researchPotWei, 4);
  $("s-block").textContent = num(s.block);
  $("s-block-d").textContent = utc(s.blockTime);
  $("stats").setAttribute("aria-busy", "false");
}

function showReport(r) {
  $("r-day").textContent = dayLabel(r.day);
  $("r-summary").textContent = r.summary || "No summary passed the check against the facts today; the lines below are the report.";
  const ul = $("r-lines");
  ul.replaceChildren();
  const line = (label, value, href) => {
    const li = el("li");
    li.append(el("span", null, label));
    const right = el("span");
    right.append(el("strong", null, value));
    if (href) right.append(" · ", link(href, "tx"));
    li.append(right);
    ul.append(li);
  };
  if (r.speedTests.length === 0) line("Speed tests opened today", "None");
  for (const t of r.speedTests) line("Speed test, " + t.bits + " bits", TEST_STATUS[t.status] || t.status, t.sealTx || t.openTx);
  const toPot = r.distribute.reduce((a, d) => a + BigInt(d.toPotWei), 0n);
  if (r.distribute.length === 0) line("Creator fees to the research pot", "None");
  else line("Creator fees to the research pot", eth(toPot, 6), r.distribute.length === 1 ? r.distribute[0].tx : null);
  line("Vaults paused through Bellwether", r.pausesSent.length === 0 ? "None" : String(r.pausesSent.length));
  for (const w of r.warnings) line("Warning", w);
  $("r-text").textContent = r.text || "";
}

function seg(cls, n, total) {
  const s = el("div", cls);
  s.style.width = total ? (100 * n) / total + "%" : "0";
  return s;
}

function showExposure(m) {
  const body = $("exp-body");
  body.replaceChildren();
  const bars = el("div", "bars");
  for (const [key, label] of [["owner", "Ownership rights"], ["upgrade", "Upgrade rights"]]) {
    const r = m.rights[key];
    const total = r.exposed + r.key + r.pq + r.other;
    const row = el("div", "bar-row");
    const top = el("div", "bar-top");
    top.append(el("strong", null, label), el("span", null, num(r.exposed) + " of " + num(total) + " behind exposed keys"));
    const track = el("div", "track");
    track.setAttribute("role", "img");
    track.setAttribute("aria-label", label + ": " + r.exposed + " exposed key, " + r.key + " key that never signed, " + r.pq + " post-quantum, " + r.other + " other");
    for (const [cls, n] of [["seg-exposed", r.exposed], ["seg-key", r.key], ["seg-pq", r.pq], ["seg-other", r.other]]) if (n > 0) track.append(seg(cls, n, total));
    row.append(top, track);
    bars.append(row);
  }
  const legend = el("ul", "legend");
  for (const [cls, text] of [["seg-exposed", "Exposed ECDSA key"], ["seg-key", "Key that never signed"], ["seg-pq", "Post-quantum keys"], ["seg-other", "Other holder"]]) {
    const li = el("li");
    li.append(el("span", "sw " + cls), text);
    legend.append(li);
  }
  const facts = el("ul", "facts");
  facts.append(el("li", null, num(m.exposedKeysHoldingDirectly) + " exposed keys hold a right themselves."));
  if (m.safes.holding) facts.append(el("li", null, num(m.safes.holding) + " Safes hold rights; in " + num(m.safes.exposedKeysMeetThreshold) + " of them the exposed signer keys reach the threshold."));
  facts.append(el("li", null, num(m.through.upgrade.safe) + " upgrade rights pass through a Safe, " + num(m.through.upgrade.timelock) + " through a timelock."));
  const foot = el("p", "muted");
  foot.append("Map of " + dayLabel(m.day).replace(", UTC", "") + ", block " + num(m.block) + ". ", link(API + "/exposure/latest", "Get it as JSON"));
  body.append(bars, legend, facts, foot);
}

async function loadReport(day) {
  try {
    showReport(await get("/reports/" + (day || "latest")));
  } catch (e) {
    $("r-day").textContent = day ? dayLabel(day) : "";
    $("r-summary").textContent = e.status === 404 ? (day ? "Tenny has no report for this day." : "Tenny has not written a report yet.") : "The report could not be loaded: " + e.message + ".";
    $("r-lines").replaceChildren();
    $("r-text").textContent = "";
  }
}

async function loadDays() {
  try {
    const days = (await get("/reports")).days.slice().reverse();
    const pick = $("r-pick");
    for (const d of days) {
      const o = el("option", null, dayLabel(d));
      o.value = d;
      pick.append(o);
    }
    pick.addEventListener("change", () => loadReport(pick.value));
    if (days.length < 2) pick.closest(".days").hidden = true;
  } catch {
    $("r-pick").closest(".days").hidden = true;
  }
}

async function load() {
  try {
    showStatus(await get("/status"));
  } catch (e) {
    const p = $("status-err");
    p.textContent = "The live reads did not load (" + e.message + "). Reload the page in a minute.";
    p.hidden = false;
    for (const id of ["s-signal", "s-rung", "s-tests", "s-pot", "s-block"]) $(id).textContent = "Not read";
    for (const id of ["s-signal-d", "s-rung-d", "s-block-d"]) $(id).textContent = "";
    $("stats").setAttribute("aria-busy", "false");
  }
  loadReport();
  loadDays();
  try {
    showExposure(await get("/exposure/latest"));
  } catch (e) {
    const p = el("p", "muted", e.status === 404 ? "The first full map is still being built; it appears here when the scan finishes." : "The map could not be loaded: " + e.message + ".");
    $("exp-body").replaceChildren(p);
  }
}

function busy(form, on) {
  // The field stays focusable while the button waits, so keyboard focus does not jump away.
  for (const x of form.elements) {
    if (x.tagName === "BUTTON") x.disabled = on;
    else x.readOnly = on;
  }
}

$("ask-form").addEventListener("submit", async (ev) => {
  ev.preventDefault();
  const form = ev.currentTarget;
  const q = $("q").value.trim();
  if (!q) return;
  const out = $("ask-out");
  out.hidden = false;
  out.replaceChildren(el("p", "meta", "Tenny is reading the data…"));
  busy(form, true);
  try {
    const r = await fetch(API + "/ask", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ question: q }) });
    const a = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(a.error || "the server answered " + r.status);
    const meta = el("p", "meta");
    if (a.dataBlock) meta.append("Read at block " + num(a.dataBlock) + ". ");
    const sources = (a.sources || []).map(safeLink).filter(Boolean);
    if (sources.length) {
      meta.append("Sources: ");
      sources.forEach((p, i) => meta.append(i ? ", " : "", link(p.href, (p.host + p.pathname).replace(/\/$/, ""))));
    }
    out.replaceChildren(el("p", null, a.answer), meta);
  } catch (e) {
    out.replaceChildren(el("p", null, "No answer: " + e.message + "."));
  } finally {
    busy(form, false);
  }
});

$("check-form").addEventListener("submit", async (ev) => {
  ev.preventDefault();
  const form = ev.currentTarget;
  const a = $("addr").value.trim();
  const out = $("check-out");
  if (!/^0x[0-9a-fA-F]{40}$/.test(a)) {
    out.replaceChildren(el("p", "muted", "An address is 0x followed by 40 hex characters."));
    return;
  }
  out.replaceChildren(el("p", "muted", "Reading the chain…"));
  busy(form, true);
  try {
    const v = await get("/vault/" + a);
    const grid = el("div", "result");
    const cell = (k, val, good) => {
      const c = el("div", "cell");
      c.append(el("span", "k", k), el("span", "val" + (good ? " yes" : ""), val));
      grid.append(c);
    };
    if (!v.isContract) {
      out.replaceChildren(el("p", "muted", "This address is a key, not a vault."));
      return;
    }
    cell("Post-quantum lock", v.lockedPostQuantum ? "Locked" : "Not locked", v.lockedPostQuantum);
    cell("Bellwether level", v.bellwetherLevel ? String(v.bellwetherLevel) : "Not following Bellwether");
    cell("Paused", v.paused ? "Yes" : "No");
    out.replaceChildren(grid);
  } catch (e) {
    out.replaceChildren(el("p", "muted", "The check did not finish: " + e.message + "."));
  } finally {
    busy(form, false);
  }
});

for (const b of document.querySelectorAll("button.copy")) {
  b.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText($(b.dataset.copy).textContent);
      b.textContent = "Copied";
    } catch {
      b.textContent = "Select and copy";
    }
    setTimeout(() => (b.textContent = "Copy"), 2000);
  });
}

load();
$("check-form").requestSubmit();
