const $ = (id) => document.getElementById(id);
const LANES = [["fixed-window", "Fixed window"], ["sliding-window", "Sliding window (two counters)"], ["sliding-log", "Sliding log (exact)"], ["token-bucket", "Token bucket"]];
const SHOWN = 30_000;
const log = Object.fromEntries(LANES.map(([path]) => [path, []]));
let busy = false;

for (const [path, name] of LANES) {
  const lane = document.createElement("div");
  lane.className = "lane";
  lane.innerHTML = "<p><b></b><span></span></p><canvas></canvas>";
  lane.querySelector("b").textContent = name;
  lane.querySelector("span").textContent = "ready";
  lane.id = path;
  $("lanes").append(lane);
}

async function ask(path, options) {
  try {
    const response = await fetch(path, options);
    $("message").textContent = "";
    return response;
  } catch {
    $("message").textContent = "The server doesn't answer.";
    return null;
  }
}

async function hit(path) {
  const at = Date.now();
  const response = await ask(`/api/${path}`);
  if (!response) return;
  log[path].push({ at, ok: response.ok });
  const left = response.headers.get("RateLimit-Remaining");
  $(path).querySelector("span").textContent = response.ok ? `${left} left` : `wait ${response.headers.get("Retry-After")} s`;
}

const send = (count) => Promise.all(LANES.flatMap(([path]) => Array.from({ length: count }, () => hit(path))));
const sleep = (ms) => new Promise((done) => setTimeout(done, ms));

// One button at a time, and always usable again afterwards.
function on(button, work) {
  button.addEventListener("click", async () => {
    if (busy) return;
    busy = true;
    const label = button.textContent;
    document.querySelectorAll("button").forEach((b) => { b.disabled = true; });
    try { await work(button); } finally {
      button.textContent = label;
      document.querySelectorAll("button").forEach((b) => { b.disabled = false; });
      busy = false;
      refresh();
    }
  });
}

document.querySelectorAll("[data-send]").forEach((button) => on(button, () => send(Number(button.dataset.send))));

// The trick against fixed windows: use up the end of one and the start of the next.
on($("edge"), async (button) => {
  $("steady").checked = false;
  let edge = Math.ceil((Date.now() + 1000) / 10_000) * 10_000;
  while (Date.now() < edge - 500) {
    button.textContent = `Waiting for the end of the window: ${Math.ceil((edge - Date.now()) / 1000)} s`;
    await sleep(100);
  }
  await send(10);
  await sleep(Math.max(0, edge + 200 - Date.now()));
  await send(10);
});

setInterval(() => { if ($("steady").checked && !document.hidden) send(1); }, 500);

const tally = (responses) => {
  const counts = {};
  for (const response of responses) if (response) counts[response.status] = (counts[response.status] ?? 0) + 1;
  const wait = responses.find((response) => response?.headers.get("Retry-After"))?.headers.get("Retry-After");
  return Object.entries(counts).map(([status, count]) => `${count} × ${status}`).join(", ") + (wait ? `; try again in ${wait} s` : "");
};
const many = (count, path, options) => Promise.all(Array.from({ length: count }, () => ask(path, options)));
const headers = () => ($("key").value ? { Authorization: `Bearer ${$("key").value}` } : {});

on($("search"), async () => { $("result").textContent = `Searches: ${tally(await many(50, "/api/search", { headers: headers() }))}`; });
on($("login"), async () => {
  const body = JSON.stringify({ email: "ann@example.com", password: "guess" });
  $("result").textContent = `Logins: ${tally(await many(8, "/api/login", { method: "POST", headers: { "Content-Type": "application/json" }, body }))}`;
});
on($("reports"), async () => { $("result").textContent = `Reports: ${tally(await many(4, "/api/report?ms=1000", { headers: headers() }))}`; });

function draw() {
  const now = Date.now();
  const style = getComputedStyle(document.documentElement);
  for (const [path] of LANES) {
    const canvas = $(path).querySelector("canvas");
    const ratio = window.devicePixelRatio || 1;
    const [width, height] = [canvas.clientWidth, canvas.clientHeight];
    if (canvas.width !== Math.round(width * ratio)) { canvas.width = Math.round(width * ratio); canvas.height = Math.round(height * ratio); }
    const c = canvas.getContext("2d");
    c.setTransform(ratio, 0, 0, ratio, 0, 0);
    c.clearRect(0, 0, width, height);
    const x = (time) => width - ((now - time) / SHOWN) * width;
    c.fillStyle = style.getPropertyValue("--line");
    for (let t = Math.floor(now / 10_000) * 10_000; t > now - SHOWN; t -= 10_000) c.fillRect(x(t), 0, 1, height);
    log[path] = log[path].filter((entry) => entry.at > now - SHOWN);
    // Requests of the same moment stand next to each other.
    let last = -Infinity;
    for (const entry of log[path]) {
      last = Math.max(last + 4, x(entry.at));
      c.fillStyle = style.getPropertyValue(entry.ok ? "--yes" : "--no");
      c.fillRect(last, height - (entry.ok ? 32 : 12), 3, entry.ok ? 32 : 12);
    }
  }
  requestAnimationFrame(draw);
}
requestAnimationFrame(draw);

const every = (seconds) => (seconds % 3600 === 0 ? `${seconds / 3600} h` : seconds % 60 === 0 ? `${seconds / 60} min` : `${seconds} s`);
async function refresh() {
  const response = await ask("/v1/limits");
  if (!response?.ok) return;
  const { rules, redis, counts } = await response.json();
  $("redis").textContent = redis;
  $("rules").replaceChildren(...rules.map((rule) => {
    const row = document.createElement("tr");
    const limit = rule.algorithm === "concurrency" ? `${rule.limit} at the same time` : `${rule.limit} in ${every(rule.per_seconds)}${rule.burst ? `, ${rule.burst} at once` : ""}`;
    const refused = (counts[`${rule.name}.refused`] ?? 0) + (counts[`${rule.name}.unavailable`] ?? 0);
    const cells = [rule.name, rule.by, limit, rule.without_redis, counts[`${rule.name}.allowed`] ?? 0, rule.shadow ? `would refuse ${counts[`${rule.name}.would_refuse`] ?? 0}` : refused];
    row.append(...cells.map((text) => Object.assign(document.createElement("td"), { textContent: text })));
    return row;
  }));
  $("saved").textContent = `Redis was asked ${counts.redis ?? 0} times. ${counts.refused_from_memory ?? 0} refusals came from memory.`;
}
refresh();
setInterval(() => { if (!document.hidden && !busy) refresh(); }, 2000);
