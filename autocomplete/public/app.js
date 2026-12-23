const $ = (id) => document.getElementById(id);
const input = $("q"), list = $("list");
const session = localStorage.getItem("session") ?? crypto.randomUUID();
localStorage.setItem("session", session);
let selected = -1, typed = "";

async function json(url, options = {}) {
  const response = await fetch(url, options);
  if (!response.ok) throw new Error(`HTTP ${response.status}`);
  return response.status === 204 ? null : response.json();
}

const typeahead = new Typeahead({
  fetchHistory: async (q, signal) => (await json(`/v1/history?${new URLSearchParams({ q, limit: 3 })}`, { signal, headers: { "X-Session-Id": session } })).searches,
  fetchSuggestions: async (q, signal) => {
    const started = performance.now();
    const answer = await json(`/v1/suggestions?${new URLSearchParams({ q })}`, { signal });
    $("info").textContent = answer.version ? `Version ${answer.version}, ${Math.round(performance.now() - started)} ms` : "No version yet: is the pipeline running?";
    return answer;
  },
  show: render,
});

function render(text, items) {
  typed = text;
  selected = -1;
  const start = text.toLowerCase().trimStart().replace(/\s+/g, " ");
  list.replaceChildren(...items.map((item, i) => {
    const li = document.createElement("li");
    li.id = `option-${i}`;
    li.role = "option";
    li.dataset.text = item.text;
    li.setAttribute("aria-selected", "false");
    const icon = document.createElement("span");
    icon.className = "icon";
    icon.textContent = item.mine ? "↺" : "⌕";
    icon.title = item.mine ? "You searched for this" : "";
    // What is new is bold; the beginning they already typed. textContent, never HTML:
    // these are other people's words.
    const words = document.createElement("span"), rest = document.createElement("b");
    const same = item.text.startsWith(start) ? start.length : 0;
    rest.textContent = item.text.slice(same);
    words.append(item.text.slice(0, same), rest);
    li.append(icon, words);
    return li;
  }));
  open(items.length > 0);
}

function open(yes) {
  list.hidden = !yes;
  input.setAttribute("aria-expanded", String(yes));
  if (!yes) select(-1, false);
}

function select(index, fill = true) {
  list.children[selected]?.setAttribute("aria-selected", "false");
  selected = index;
  const li = list.children[index];
  li?.setAttribute("aria-selected", "true");
  li ? input.setAttribute("aria-activedescendant", li.id) : input.removeAttribute("aria-activedescendant");
  if (fill) input.value = li ? li.dataset.text : typed;
}

async function search(query) {
  typeahead.cancel();
  open(false);
  if (!query.trim()) return;
  input.value = query;
  $("result").textContent = `You searched for “${query.trim()}”.`;
  try {
    await json("/v1/searches", { method: "POST", headers: { "Content-Type": "application/json", "X-Session-Id": session }, body: JSON.stringify({ query }) });
    typeahead.known.clear(); // the history has changed
  } catch { /* counting it is not their problem */ }
}

input.addEventListener("input", () => typeahead.type(input.value));
input.addEventListener("focus", () => typeahead.type(input.value));
input.addEventListener("blur", () => { typeahead.cancel(); open(false); });
input.addEventListener("keydown", (event) => {
  const count = list.hidden ? 0 : list.children.length;
  if (event.key === "Escape") { typeahead.cancel(); if (count) { event.preventDefault(); input.value = typed; open(false); } }
  if (!count || !["ArrowDown", "ArrowUp"].includes(event.key)) return;
  event.preventDefault();
  const step = event.key === "ArrowDown" ? 1 : -1;
  // One place more than there are entries: what they typed themselves.
  select(((selected + 1 + step + count + 1) % (count + 1)) - 1);
});
$("form").addEventListener("submit", (event) => { event.preventDefault(); search(input.value); });
list.addEventListener("mousedown", (event) => event.preventDefault()); // or the input loses focus before the click
list.addEventListener("click", (event) => { const li = event.target.closest("li"); if (li) search(li.dataset.text); });
$("forget").onclick = async () => {
  try {
    await json("/v1/history", { method: "DELETE", headers: { "X-Session-Id": session } });
    typeahead.forget();
    $("result").textContent = "Your searches are forgotten.";
  } catch (error) { $("result").textContent = `That didn't work: ${error.message}`; }
};
