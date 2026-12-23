const $ = (id) => document.getElementById(id);
const number = new Intl.NumberFormat("en-US");

async function call(path, body) {
  let response;
  try {
    response = await fetch(path, body ? { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) } : undefined);
  } catch { throw new Error("The page's server doesn't answer."); }
  const data = await response.json();
  if (!response.ok) throw new Error(data.error);
  return data;
}

function element(name, className, ...children) {
  const node = document.createElement(name);
  if (className) node.className = className;
  node.append(...children);
  return node;
}

function card(node, isolated) {
  const cut = isolated.includes(node.id);
  if (node.down) {
    return element("div", "node down", element("h3", "", `Node ${node.id}`, element("span", "role", "no answer")), element("p", "numbers", "dead or frozen"));
  }
  const role = node.role.replace("_", "-");
  const log = node.tail.map(([index, term, what]) => {
    const box = element("div", `entry${index > node.commit ? " open" : ""}`, String(term));
    box.style.setProperty("--hue", (term * 67) % 360);
    box.title = `#${index}, term ${term}: ${what ?? "no-op of a new leader"}${index > node.commit ? " (not committed here yet)" : ""}`;
    return box;
  });
  const button = element("button", "quiet", cut ? "Join again" : "Cut off");
  button.type = "button";
  button.addEventListener("click", () => act(cut ? "/join" : "/isolate", { node: node.id }, button));
  return element("div", `node ${node.role}${cut ? " cut" : ""}`,
    element("h3", "", `Node ${node.id}`, element("span", "role", role)),
    element("p", "numbers", `term ${node.term} · commit ${number.format(node.commit)} · ${node.keys} keys${node.leader && node.role !== "leader" ? ` · leader ${node.leader}` : ""}`),
    element("div", "log", ...log), button);
}

async function act(path, body, button) {
  button.disabled = true;
  try { await call(path, body); await refreshOnce(); } catch (error) { $("error").textContent = error.message; }
  button.disabled = false;
}

async function refreshOnce() {
  try {
    const { nodes, isolated } = await call("/cluster");
    $("nodes").replaceChildren(...nodes.map((node) => card(node, isolated)));
    const up = nodes.filter((node) => !node.down);
    const leader = up.filter((node) => node.role === "leader").sort((a, b) => b.term - a.term)[0];
    $("summary").textContent = leader ? `Node ${leader.id} leads in term ${leader.term}. ${up.length} of ${nodes.length} answer.` : `No leader right now. ${up.length} of ${nodes.length} answer.`;
    $("heal").disabled = !isolated.length;
    $("error").textContent = "";
  } catch (error) { $("error").textContent = error.message; }
}

async function refresh() {
  if (!document.hidden) await refreshOnce();
  setTimeout(refresh, 500);
}

$("heal").addEventListener("click", (event) => act("/heal", {}, event.target));
$("kv").addEventListener("submit", async (event) => {
  event.preventDefault();
  const form = event.target;
  const get = event.submitter?.name === "get";
  for (const button of form.querySelectorAll("button")) button.disabled = true;
  $("result").textContent = "";
  try {
    if (get) {
      const { value } = await call("/get", { key: form.key.value });
      $("result").textContent = value === null ? `${form.key.value} isn't there.` : `${form.key.value} = ${value}`;
    } else {
      await call("/put", { key: form.key.value, value: form.value.value });
      $("result").textContent = `Committed: ${form.key.value} = ${form.value.value}`;
    }
  } catch (error) { $("result").textContent = error.message; }
  for (const button of form.querySelectorAll("button")) button.disabled = false;
});
refresh();
