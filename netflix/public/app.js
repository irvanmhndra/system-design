// The site: profiles, home rows, search, details, the player, and behind the scenes.
const $ = (id) => document.getElementById(id);
const device = sessionStorage.device || (sessionStorage.device = "browser-" + Math.random().toString(36).slice(2, 7));
const state = { profile: localStorage.profile || "", region: localStorage.region || "jakarta", link: localStorage.link || "3000" };
let hls = null;
let watching = null; // { title, sources, stalls, startedAt, startup, timer, bitrates, failovers, lastEdge }

function el(tag, props = {}, ...children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(props)) {
    if (key === "class") node.className = value;
    else if (key.startsWith("on")) node.addEventListener(key.slice(2), value);
    else if (key === "dataset") Object.assign(node.dataset, value);
    else node.setAttribute(key, value);
  }
  for (const child of children.flat()) if (child != null) node.append(child instanceof Node ? child : String(child));
  return node;
}

async function api(path, body) {
  const response = await fetch(path, body ? { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body), keepalive: true } : {});
  const data = await response.json().catch(() => ({}));
  if (!response.ok) throw new Error(data.error || `${response.status}`);
  return data;
}

function report(error) { $("error").textContent = error ? error.message || String(error) : ""; }
const query = () => `profile=${encodeURIComponent(state.profile)}&region=${state.region}&link=${state.link}`;
const clock = (seconds) => `${Math.floor(seconds / 60)}:${String(Math.floor(seconds % 60)).padStart(2, "0")}`;

// Views
function show(view) {
  document.querySelectorAll(".view").forEach((node) => node.classList.toggle("on", node.id === view));
  document.querySelectorAll("nav a").forEach((link) => link.classList.toggle("on", link.dataset.view === view));
}

function route() {
  const view = location.hash.slice(1) || "home";
  if (view === "scenes") { show("scenes"); return scenes(); }
  if (!state.profile) return profiles();
  show("home");
  home();
}

function profiles() {
  show("profiles");
  const list = $("profile-list");
  list.replaceChildren(...["ana", "budi", "kids"].map((name) => el("button", { type: "button", class: "quiet", onclick: () => pick(name) }, name)));
}

function pick(name) {
  state.profile = localStorage.profile = name;
  $("who").textContent = `${name} ▾`;
  location.hash = "home";
  route();
}

// Home
async function home() {
  try {
    const data = await api(`/api/home?${query()}`);
    const rows = data.rows.filter((row) => row.items.length).map((row) =>
      el("section", { class: "plain" }, el("h2", {}, row.title), el("div", { class: "row-items" }, row.items.map(card))));
    $("home").replaceChildren(...rows);
    report();
  } catch (error) { report(error); }
}

function card(item) {
  const label = el("div", { class: "label" }, el("b", {}, item.name), el("span", {}, item.genre));
  const parts = [el("img", { src: item.poster, alt: "", loading: "lazy" }), el("div", { class: "shade" }), label];
  if (!item.released) parts.push(el("span", { class: "badge" }, "Coming soon"));
  else if (item.id === "t000") parts.push(el("span", { class: "badge" }, "New"));
  if (item.position) parts.push(el("div", { class: "progress" }, el("i", { style: `width:${Math.min(100, item.position / (item.minutes * 60) * 100)}%` })));
  return el("button", { type: "button", class: "card", title: item.name, onclick: () => details(item.id) }, parts);
}

// Search: as you type, a moment after the last key.
let searching = null;
$("search").addEventListener("input", () => {
  clearTimeout(searching);
  searching = setTimeout(async () => {
    const q = $("search").value.trim();
    if (!q) return route();
    try {
      const data = await api(`/api/search?q=${encodeURIComponent(q)}`);
      show("results");
      $("results-title").textContent = data.items.length ? `Results for “${q}”` : `Nothing found for “${q}”`;
      $("results-list").replaceChildren(...data.items.map(card));
      report();
    } catch (error) { report(error); }
  }, 200);
});

// Details
async function details(id) {
  try {
    const item = await api(`/api/titles/${id}?${query()}`);
    $("d-poster").src = item.poster;
    $("d-name").textContent = item.name;
    $("d-meta").textContent = `${item.genre} · ${item.minutes} min` + (item.released ? "" : " · coming soon");
    const resume = item.position > 4 && item.position < item.minutes * 60 * 0.95;
    $("d-play").textContent = !item.released ? "Not out yet" : resume ? `Resume from ${clock(item.position)}` : "Play";
    $("d-play").disabled = !item.released;
    $("d-play").onclick = () => watch(id, null);
    $("d-start").hidden = !resume;
    $("d-start").onclick = () => watch(id, 0);
    $("d-similar").replaceChildren(...item.similar.map(card));
    $("details").hidden = false;
  } catch (error) { report(error); }
}

// The player
async function watch(id, from) {
  try {
    const play = await api(`/api/play/${id}?${query()}`);
    $("details").hidden = true;
    $("watch").hidden = false;
    $("w-name").textContent = play.title.name;
    $("w-stalls").textContent = "0";
    const sources = Object.fromEntries(play.sources.map(([name, url]) => [new URL(url).port, name]));
    $("w-sources").textContent = `Steering's order for ${state.region}: ${play.sources.map(([name]) => name).join(" → ")}. It is asked again every 3 s; a source that fails is skipped.`;
    watching = { title: id, sources, stalls: 0, stalled: 0, stallFrom: null, startedAt: performance.now(), startup: null, bitrates: [], failovers: 0, lastEdge: null, from: from ?? play.resume };
    const video = $("video");
    if (hls) hls.destroy();
    if (!window.Hls || !Hls.isSupported()) {
      if (!video.canPlayType("application/vnd.apple.mpegurl")) throw new Error("this browser can't play HLS");
      video.src = play.master;
    } else {
      const quick = { maxTimeToFirstByteMs: 2500, maxLoadTimeMs: 8000, timeoutRetry: { maxNumRetry: 0, retryDelayMs: 0, maxRetryDelayMs: 0 }, errorRetry: { maxNumRetry: 1, retryDelayMs: 300, maxRetryDelayMs: 1000 } };
      hls = new Hls({ startPosition: watching.from, fragLoadPolicy: { default: quick }, playlistLoadPolicy: { default: quick }, contentSteeringEnabled: true });
      hls.loadSource(play.master);
      hls.attachMedia(video);
      hls.on(Hls.Events.FRAG_LOADED, (_, data) => watching && watching.bitrates.push(hls.levels[data.frag.level]?.bitrate || 0));
      hls.on(Hls.Events.ERROR, (_, data) => { if (watching && data.details && data.details.startsWith("frag")) watching.failovers += 1; });
      hls.on(Hls.Events.MANIFEST_PARSED, () => video.play().catch(() => {}));
    }
    video.currentTime = watching.from;
    watching.timer = setInterval(tick, 500);
    watching.saver = setInterval(save, 5000);
  } catch (error) { report(error); }
}

const video = $("video");
video.addEventListener("playing", () => {
  if (!watching) return;
  if (watching.startup === null) watching.startup = (performance.now() - watching.startedAt) / 1000;
  if (watching.stallFrom) { watching.stalled += (performance.now() - watching.stallFrom) / 1000; watching.stallFrom = null; }
});
video.addEventListener("waiting", () => {
  if (!watching || watching.startup === null || video.ended) return;
  watching.stalls += 1;
  watching.stallFrom = performance.now();
  $("w-stalls").textContent = watching.stalls;
});
video.addEventListener("pause", () => save());

function tick() {
  if (!watching) return;
  const level = hls && hls.levels[hls.currentLevel];
  if (level) {
    const port = new URL(level.url instanceof Array ? level.url[0] : level.url).port;
    const edge = watching.sources[port] || level.pathwayId || "?";
    $("w-edge").textContent = edge;
    $("w-level").textContent = `${level.height}p · ${Math.round(level.bitrate / 1150)} kbps`;
    watching.lastEdge = edge;
    $("w-freeze").disabled = edge === "origin";
  }
  const buffered = video.buffered;
  let ahead = 0;
  for (let i = 0; i < buffered.length; i++) if (buffered.start(i) <= video.currentTime + 0.2 && buffered.end(i) > video.currentTime) ahead = buffered.end(i) - video.currentTime;
  $("w-buffer").textContent = `${ahead.toFixed(1)} s`;
}

function save() {
  if (!watching || !video.currentTime) return;
  api("/api/progress", { profile: state.profile, title: watching.title, position: video.currentTime, at: Date.now() / 1000, device }).catch(() => {});
}

function stop() {
  if (!watching) return;
  save();
  const bitrates = watching.bitrates.filter(Boolean);
  api("/api/session", { region: state.region, who: "browser", startup: watching.startup || 0, stalls: watching.stalls, stalled: watching.stalled,
    bitrate: bitrates.length ? bitrates.reduce((a, b) => a + b, 0) / bitrates.length / 1150 : 0, failovers: watching.failovers,
    watched: Math.max(0, video.currentTime - watching.from) }).catch(() => {});
  clearInterval(watching.timer);
  clearInterval(watching.saver);
  watching = null;
  if (hls) { hls.destroy(); hls = null; }
  video.removeAttribute("src");
  video.load();
  $("watch").hidden = true;
  route();
}
window.addEventListener("pagehide", save);

$("w-freeze").addEventListener("click", async () => {
  const edge = watching && watching.lastEdge;
  if (!edge || edge === "origin") return;
  try {
    await api(`/api/edges/${edge}/freeze`, {});
    $("w-freeze").textContent = `${edge} is down for 20 s`;
    setTimeout(() => { $("w-freeze").textContent = "Take this edge down for 20 s"; }, 20000);
  } catch (error) { report(error); }
});

document.addEventListener("click", (event) => {
  if (event.target.closest("[data-close]")) {
    if (event.target.closest("#watch")) stop();
    else $("details").hidden = true;
  } else if (event.target.id === "details") $("details").hidden = true;
});
document.addEventListener("keydown", (event) => {
  if (event.key !== "Escape") return;
  if (!$("watch").hidden) stop();
  else $("details").hidden = true;
});

// Behind the scenes
let scenesTimer = null;
async function scenes() {
  clearTimeout(scenesTimer);
  if (location.hash !== "#scenes") return;
  try {
    const title = $("steer-title").value || "t000";
    const ops = await api(`/api/ops?title=${title}`);
    drawScenes(ops);
    report();
  } catch (error) { report(error); }
  scenesTimer = setTimeout(scenes, 1000);
}

function drawScenes(ops) {
  $("release").disabled = ops.released;
  $("released").textContent = ops.released ? "The new series is out: everyone can play it." : "The new series is announced: edges hold it already, nobody may play it yet.";
  $("edges").replaceChildren(...ops.edges.map((edge) => {
    const load = edge.load || 0;
    const meter = el("div", { class: "meter" }, el("i", { class: load > 1 ? "over" : load > 0.85 ? "busy" : "", style: `width:${Math.min(100, load * 100)}%` }));
    const lines = [
      el("h3", {}, el("span", {}, edge.name, " ", el("span", { class: "dim small" }, edge.region)), el("span", { class: `state ${edge.up ? "up" : "down"}` }, edge.up ? "up" : "no answer")),
      meter,
      el("p", {}, `${Math.round((edge.kbps || 0) / 1000)} of ${Math.round((edge.capacity_kbps || 0) / 1000)} Mbps · ${edge.active || 0} sending`),
      el("p", { class: "dim" }, edge.name === "origin" ? "every title" : `${edge.titles.length} titles` + (edge.capacity_kb ? `, ${(edge.used_kb / 1e3).toFixed(0)} of ${(edge.capacity_kb / 1e3).toFixed(0)} MB` : "")),
    ];
    if (edge.filling) lines.push(el("p", { class: "warn" }, `copying ${edge.filling}, ${edge.missing} to go`));
    const filled = Object.entries(edge.filled_kb || {});
    if (filled.length) lines.push(el("p", { class: "dim small" }, "filled from " + filled.map(([from, kb]) => `${from} ${(kb / 1e3).toFixed(0)} MB`).join(", ")));
    if (edge.titles.includes("t000")) lines.push(el("p", { class: "small" }, el("span", { class: "chip" }, "holds the new series")));
    return el("div", { class: "edge" }, lines);
  }));

  const select = $("steer-title");
  if (!select.options.length) {
    const picks = ["t000", ...Array.from({ length: 30 }, (_, i) => `t${String(i + 1).padStart(3, "0")}`)];
    select.replaceChildren(...picks.map((id) => el("option", { value: id }, id === "t000" ? "the new series" : id)));
    select.addEventListener("change", scenes);
  }
  $("steering").replaceChildren(
    el("tr", {}, el("th", {}, "region"), el("th", {}, `${ops.steering.title.name}: where to go`)),
    ...Object.entries(ops.steering.regions).map(([region, list]) => el("tr", {}, el("td", {}, region), el("td", {}, list.join(" → ")))));

  const s = ops.sessions;
  const numbers = [["plays", s.count], ["startup, median", s.startup_median == null ? "–" : `${s.startup_median} s`], ["startup, 9 in 10", s.startup_p90 == null ? "–" : `${s.startup_p90} s`],
    ["time stalled", `${(s.rebuffer * 100).toFixed(2)}%`], ["mean quality", `${s.bitrate} kbps`], ["sources skipped", s.failovers]];
  $("sessions").replaceChildren(...numbers.map(([label, value]) => el("div", {}, el("dt", {}, label), el("dd", {}, value))));

  $("nights").replaceChildren(...(ops.nights.length ? ops.nights.map((night) =>
    el("li", {}, `${new Date(night.at * 1000).toLocaleTimeString()}: ${Object.values(night.titles).reduce((a, b) => a + b, 0)} titles planned on ${Object.keys(night.titles).length} edges`))
    : [el("li", { class: "empty" }, "No night yet: the first comes 2 s after the start.")]));
  $("trending").replaceChildren(...Object.entries(ops.trending).map(([region, list]) =>
    el("p", {}, el("b", {}, region), ": ", list.length ? list.map(([name, n]) => `${name} (${n})`).join(", ") : el("span", { class: "empty" }, "nothing played yet"))));
}

$("release").addEventListener("click", () => api("/api/release", {}).then(scenes).catch(report));
$("night").addEventListener("click", () => api("/api/night", {}).then(scenes).catch(report));

// Settings
$("region").value = state.region;
$("link").value = state.link;
$("region").addEventListener("change", () => { state.region = localStorage.region = $("region").value; route(); });
$("link").addEventListener("change", () => { state.link = localStorage.link = $("link").value; });
$("who").textContent = state.profile ? `${state.profile} ▾` : "Profiles";
$("who").addEventListener("click", () => { state.profile = ""; localStorage.removeItem("profile"); profiles(); });
window.addEventListener("hashchange", () => { $("search").value = ""; route(); });
route();
