// The app's side: fetch a link, play it, report the play when it ends or is
// skipped. Plays are queued and sent in a batch, each with its own id, so a
// retry after a lost answer is a duplicate on the server, not a second play.
const $ = (id) => document.getElementById(id);
const audio = $("audio");
let current = null; // { track, startedAt, id }
const queue = JSON.parse(localStorage.getItem("plays") || "[]");

async function api(path, options = {}) {
  const response = await fetch(path, {
    ...options,
    headers: { Authorization: `Bearer ${$("token").value.trim()}`, "Content-Type": "application/json" },
  });
  const body = response.status === 204 ? null : await response.json();
  if (!response.ok) throw new Error(body?.error?.message || response.statusText);
  return body;
}

function say(text, error = false) {
  $("log").textContent = text;
  $("log").className = error ? "error" : "";
}

function row(track, extra) {
  const li = document.createElement("li");
  const what = document.createElement("div");
  what.className = "what";
  const title = document.createElement("b");
  title.textContent = track.title;
  const artist = document.createElement("span");
  artist.textContent = `${track.artist} · ${track.genre}`;
  what.append(title, artist);
  const play = document.createElement("button");
  play.type = "button";
  play.textContent = "Play";
  play.addEventListener("click", () => start(track));
  li.append(what);
  if (extra) {
    const tag = document.createElement("span");
    tag.className = "tag";
    tag.textContent = extra;
    li.append(tag);
  }
  li.append(play);
  return li;
}

function fill(list, tracks, empty, tag) {
  list.replaceChildren(...(tracks.length ? tracks.map((t) => row(t, tag?.(t))) : [Object.assign(document.createElement("li"), { className: "empty", textContent: empty })]));
}

const reasons = { similar_listeners: "people like you", popular_in_genre: "popular in your genre", new_release: "new release" };

async function load() {
  try {
    const me = await api("/v1/me");
    $("me").textContent = `Hi ${me.name} — ${me.streams_this_month} streams this month`;
    const weekly = await api("/v1/me/discover-weekly");
    $("week").textContent = weekly.week ? `week of ${weekly.week}` : "";
    fill($("weekly"), weekly.tracks, "Nothing yet: the first weekly build hasn't finished.", (t) => reasons[t.because]);
  } catch (e) {
    $("me").textContent = "";
    fill($("weekly"), [], "");
    say(e.message, true);
  }
}

async function start(track) {
  finish("stopped");
  try {
    const link = await api(`/v1/tracks/${track.id}/stream`);
    audio.src = link.url;
    await audio.play();
    current = { track, startedAt: new Date().toISOString(), id: crypto.randomUUID() };
    $("now").textContent = `${track.title} — ${track.artist} (${link.kbps} kbps)`;
    $("skip").disabled = false;
    say("");
  } catch (e) {
    say(e.message, true);
  }
}

// Under 30 seconds it isn't a stream; the server decides, the app just reports.
function finish(reason) {
  if (!current) return;
  const ms = Math.round(audio.currentTime * 1000);
  queue.push({ id: current.id, track_id: current.track.id, started_at: current.startedAt, ms_played: ms, reason });
  localStorage.setItem("plays", JSON.stringify(queue));
  current = null;
  $("skip").disabled = true;
  send();
}

async function send() {
  if (!queue.length) return;
  const batch = queue.slice(0, 500);
  try {
    const result = await api("/v1/plays", { method: "POST", body: JSON.stringify({ plays: batch }) });
    queue.splice(0, batch.length);
    localStorage.setItem("plays", JSON.stringify(queue));
    say(`Reported: ${result.accepted} new, ${result.duplicates} duplicate, ${result.rejected.length} rejected`);
    load();
  } catch (e) {
    say(`Kept ${queue.length} plays to send later: ${e.message}`, true);
  }
}

$("skip").addEventListener("click", () => {
  finish("skipped");
  audio.pause();
  $("now").textContent = "Nothing playing";
});
audio.addEventListener("ended", () => finish("finished"));

let typing;
$("q").addEventListener("input", () => {
  clearTimeout(typing);
  const q = $("q").value.trim();
  if (q.length < 2) return fill($("results"), [], "");
  typing = setTimeout(async () => {
    try {
      const found = await api(`/v1/search?q=${encodeURIComponent(q)}`);
      fill($("results"), found.tracks, "No tracks match.");
    } catch (e) {
      say(e.message, true);
    }
  }, 200);
});
$("token").addEventListener("change", load);
window.addEventListener("online", send);
load();
send();
