// Shared by the pages: the token in localStorage, and fetch with the error envelope.
const App = {
  token: () => localStorage.getItem("token"),
  setToken: (token) => token ? localStorage.setItem("token", token) : localStorage.removeItem("token"),

  async api(path, { method = "GET", body, headers = {}, raw = false } = {}) {
    const h = { ...headers };
    if (App.token()) h.Authorization = `Bearer ${App.token()}`;
    if (body !== undefined && !raw) h["Content-Type"] = "application/json";
    const response = await fetch(path, { method, headers: h, body: raw ? body : body === undefined ? undefined : JSON.stringify(body) });
    const text = await response.text();
    const data = text && response.headers.get("content-type")?.includes("json") ? JSON.parse(text) : null;
    if (!response.ok) {
      const error = new Error(data?.error?.message || `HTTP ${response.status}`);
      Object.assign(error, { status: response.status, code: data?.error?.code, headers: response.headers });
      throw error;
    }
    return { data, headers: response.headers, status: response.status };
  },

  async me() {
    if (!App.token()) return null;
    try { return (await App.api("/v1/me")).data; } catch (e) { if (e.status === 401) App.setToken(null); return null; }
  },

  async header() {
    const me = await App.me();
    document.querySelector(".who").textContent = me ? `Signed in as ${me.name}` : "Not signed in";
    return me;
  },

  el(tag, attributes = {}, ...children) {
    const node = document.createElement(tag);
    for (const [key, value] of Object.entries(attributes)) {
      if (key.startsWith("on")) node.addEventListener(key.slice(2), value);
      else if (value !== null && value !== undefined && value !== false) node.setAttribute(key, value === true ? "" : value);
    }
    node.append(...children.flat().filter((child) => child !== null && child !== undefined));
    return node;
  },

  duration(seconds) {
    if (seconds == null) return "";
    const s = Math.round(seconds);
    return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;
  },

  views: (n) => `${n.toLocaleString("en")} view${n === 1 ? "" : "s"}`,

  card(video) {
    return App.el("a", { class: "card", href: `/watch.html?v=${video.id}` },
      App.el("img", { src: video.thumbnail_url, alt: "", loading: "lazy" }),
      App.el("div", { class: "title" }, video.title),
      App.el("div", { class: "muted" }, `${video.channel.name} · ${App.views(video.view_count)} · ${App.duration(video.duration_seconds)}`));
  },
};
