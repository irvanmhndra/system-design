const $ = (id) => document.getElementById(id);
const CHUNK = 1024 * 1024; // the server takes up to 8 MB; small chunks lose less on a bad connection
let me = null, paused = false, cursor = null, poll = null;

async function hex(buffer) {
  const digest = await crypto.subtle.digest("SHA-256", buffer);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

// The whole file is hashed first: the server checks the last byte's commit against it.
async function upload(event) {
  event.preventDefault();
  const file = $("file").files[0];
  if (!file) return;
  paused = false;
  $("start").disabled = true; $("pause").disabled = false; $("progress").hidden = false;
  try {
    status("Reading the file…");
    const sha256 = await hex(await file.arrayBuffer());
    // The same file again (after a reload, or a pause) goes on where it was.
    const key = `upload:${me.id}:${sha256}`;
    let upload = null;
    if (localStorage.getItem(key)) {
      try { upload = (await App.api(`/v1/uploads/${localStorage.getItem(key)}`)).data; } catch (e) { upload = null; }
      if (upload && upload.state !== "uploading") upload = null;
    }
    if (!upload) {
      upload = (await App.api("/v1/uploads", { method: "POST", body: { filename: file.name, size: file.size, sha256, title: $("title").value || undefined, visibility: $("visibility").value } })).data;
      localStorage.setItem(key, upload.id);
    }
    let offset = upload.offset;
    while (offset < file.size) {
      if (paused) { status(`Paused at ${percent(offset, file.size)}. Press Upload to go on.`); return; }
      show(offset, file.size);
      try {
        const response = await App.api(`/v1/uploads/${upload.id}`, { method: "PATCH", raw: true, body: file.slice(offset, offset + CHUNK), headers: { "Upload-Offset": String(offset), "Content-Type": "application/offset+octet-stream" } });
        offset = Number(response.headers.get("Upload-Offset"));
        upload = response.data;
      } catch (e) {
        if (e.code === "offset_mismatch") { offset = Number(e.headers.get("Upload-Offset")); continue; } // a chunk whose answer was lost
        if (e.code === "checksum_mismatch" || e.code === "upload_lost" || e.code === "not_uploading") { localStorage.removeItem(key); throw e; }
        status(`Connection problem (${e.message}); trying again…`);
        await new Promise((resolve) => setTimeout(resolve, 2000));
        offset = Number((await fetch(`/v1/uploads/${upload.id}`, { method: "HEAD", headers: { Authorization: `Bearer ${App.token()}` } })).headers.get("Upload-Offset") ?? offset);
      }
    }
    localStorage.removeItem(key);
    show(file.size, file.size);
    status("Uploaded. Processing starts now; the video can be watched when the lowest quality is ready.");
    $("upload").reset();
    reload();
  } catch (e) {
    status(`Upload failed: ${e.message}`, true);
  } finally {
    $("start").disabled = false; $("pause").disabled = true;
  }
}

const percent = (done, total) => `${Math.floor((done / total) * 100)}%`;
function show(done, total) { $("progress").value = (done / total) * 100; status(`Uploading… ${percent(done, total)} of ${(total / 1e6).toFixed(1)} MB`); }
function status(text, error = false) { $("status").textContent = text; $("status").className = error ? "error" : "muted"; }

function row(video) {
  const state = video.state === "processing" && video.processing ? `processing ${video.processing.tasks_done}/${video.processing.tasks_total}` : video.state;
  const visibility = App.el("select", { onchange: async (e) => { try { await App.api(`/v1/videos/${video.id}`, { method: "PATCH", body: { visibility: e.target.value } }); } catch (err) { alert(err.message); } } },
    ...["public", "unlisted", "private"].map((v) => App.el("option", { selected: v === video.visibility }, v)));
  const remove = App.el("button", { onclick: async () => {
    if (!confirm(`Delete "${video.title}"? This can't be undone.`)) return;
    try { await App.api(`/v1/videos/${video.id}`, { method: "DELETE" }); reload(); } catch (err) { alert(err.message); }
  } }, "Delete");
  return App.el("tr", { "data-id": video.id },
    App.el("td", { class: "title" }, video.state === "ready" ? App.el("a", { href: `/watch.html?v=${video.id}` }, video.title) : video.title,
      video.error ? App.el("div", { class: "error" }, video.error) : null),
    App.el("td", {}, App.el("span", { class: "pill" }, state)),
    App.el("td", { class: "hide-small" }, video.renditions.map((r) => App.el("span", { class: "pill", title: r.state }, r.state === "ready" ? r.name : `${r.name} …`)), " "),
    App.el("td", {}, visibility),
    App.el("td", {}, remove));
}

async function load(append) {
  const { data } = await App.api(`/v1/channels/${me.id}/videos${append && cursor ? `?cursor=${encodeURIComponent(cursor)}` : ""}`);
  // The list has no renditions; the detail has them, and the progress.
  const details = await Promise.all(data.videos.map((v) => App.api(`/v1/videos/${v.id}`).then((r) => r.data)));
  if (!append) $("videos").replaceChildren();
  $("videos").append(...details.map(row));
  $("none").hidden = $("videos").children.length > 0;
  $("table").hidden = !$("none").hidden;
  cursor = data.next_cursor;
  $("more").hidden = !cursor;
  clearTimeout(poll);
  if (details.some((v) => v.state === "processing" || v.renditions.some((r) => r.state === "pending"))) poll = setTimeout(reload, 2000);
}
const reload = () => load(false).catch((e) => status(`Couldn't load your videos: ${e.message}`, true));

async function enter() {
  me = await App.header();
  $("signin").hidden = !!me; $("studio").hidden = !me;
  if (me) { $("channel").textContent = me.name; reload(); }
}

$("signup").onsubmit = async (e) => {
  e.preventDefault();
  try {
    const { data } = await App.api("/v1/users", { method: "POST", body: { name: $("name").value } });
    App.setToken(data.token);
    await enter();
    $("new-token").hidden = false;
    $("new-token").textContent = `Your token (shown once; keep it to sign in elsewhere): ${data.token}`;
  } catch (err) { $("signin-error").textContent = err.message; }
};
$("use-token").onsubmit = async (e) => {
  e.preventDefault();
  App.setToken($("token").value.trim());
  if (!(await App.me())) { $("signin-error").textContent = "That token doesn't work."; return; }
  enter();
};
$("signout").onclick = () => { App.setToken(null); clearTimeout(poll); enter(); };
$("upload").onsubmit = upload;
$("pause").onclick = () => { paused = true; $("pause").disabled = true; };
$("more").onclick = () => load(true);
enter();
