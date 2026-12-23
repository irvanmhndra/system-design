const $ = (id) => document.getElementById(id);
const number = new Intl.NumberFormat("en-US");
let topic = null;
let cluster = null;

async function call(path, options) {
  let response;
  try { response = await fetch(path, options); } catch { throw new Error("The page's server doesn't answer."); }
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

const small = (text) => element("small", "", text);
const known = (value) => (value === null || value === undefined ? "?" : number.format(value));

function showBrokers() {
  $("brokers").replaceChildren(...cluster.brokers.map((broker) =>
    element("div", `broker${broker.alive ? "" : " dead"}`, element("b", "", `Broker ${broker.id}`), small(broker.alive ? `leads ${broker.leads} · port ${broker.port}` : "dead"))));
}

function showTopics() {
  const names = cluster.topics.map((one) => one.name).sort((a, b) => a.startsWith("__") - b.startsWith("__") || a.localeCompare(b));
  if (!names.includes(topic)) topic = names[0] ?? null;
  if ($("topics").dataset.names !== names.join()) {
    $("topics").dataset.names = names.join();
    $("topics").replaceChildren(...names.map((name) => {
      const button = element("button", "", name);
      button.addEventListener("click", () => { topic = name; $("messages").replaceChildren(); refreshOnce(); });
      return button;
    }));
  }
  for (const button of $("topics").children) button.setAttribute("aria-pressed", button.textContent === topic);
}

function showPartitions() {
  const one = cluster.topics.find((found) => found.name === topic);
  if (!one) return $("partitions").replaceChildren("No topics yet. Start bin/shop, or bin/kafka create NAME 3.");
  $("partitions").replaceChildren(...one.partitions.map((partition, i) =>
    element("div", "partition", element("b", "", String(i)), ...partition.replicas.map((id) => {
      const leads = partition.leader === id;
      const role = leads ? "leader" : partition.isr.includes(id) ? "in sync" : "behind";
      return element("div", `copy${leads ? " leader" : ""}${partition.isr.includes(id) ? "" : " out"}`, known(partition.ends[id]), small(`${id}: ${role}`));
    }))));
}

function showGroups() {
  const groups = cluster.groups.filter((group) => Object.keys(group.members).length || group.offsets.some(([name]) => name === topic));
  if (!groups.length) return $("groups").replaceChildren("Nobody reads.");
  const lag = (group, name, i) => {
    const partition = cluster.topics.find((one) => one.name === name)?.partitions[i];
    const offset = group.offsets.find((one) => one[0] === name && one[1] === i)?.[2] ?? partition?.start;
    return partition?.committed == null ? null : Math.max(0, partition.committed - offset);
  };
  const sum = (group, list) => { const all = list.map(([name, i]) => lag(group, name, i)); return all.includes(null) ? "?" : number.format(all.reduce((a, b) => a + b, 0)); };
  $("groups").replaceChildren(...groups.flatMap((group) => {
    const members = Object.entries(group.members).sort();
    return [element("h3", "", `${group.group} `, small(`${sum(group, group.offsets)} behind`)), ...(members.length ? members.map(([id, has]) =>
      element("div", "member", element("span", "", id, small(` ${has.map(([name, i]) => `${name}-${i}`).join(" ") || "waits"}`)), element("span", "lag", `${sum(group, has)} behind`))) : [element("div", "member", "nobody is there")])];
  }));
}

async function refreshOnce() {
  try {
    cluster = await call("/cluster");
    showBrokers();
    showTopics();
    showPartitions();
    showGroups();
    $("send").querySelector("button").disabled = !topic || topic.startsWith("__");
    if (topic) {
      const wanted = topic;
      const messages = await call(`/messages?topic=${encodeURIComponent(wanted)}`);
      if (wanted === topic) $("messages").replaceChildren(...messages.map((one) => element("li", "", small(`${one.partition}-${one.offset}${one.key ? ` · ${one.key}` : ""} `), document.createElement("br"), one.value)));
    }
    $("error").textContent = "";
  } catch (error) { $("error").textContent = error.message; }
}

async function refresh() {
  if (!document.hidden) await refreshOnce();
  setTimeout(refresh, 1000);
}

$("send").addEventListener("submit", async (event) => {
  event.preventDefault();
  const form = event.target;
  const button = form.querySelector("button");
  button.disabled = true;
  $("result").textContent = "";
  try {
    const { partition, offset } = await call("/messages", { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ topic, key: form.key.value, value: form.value.value }) });
    $("result").textContent = `Committed as ${partition}-${offset}.`;
    form.value.value = "";
  } catch (error) { $("result").textContent = error.message; }
  button.disabled = false;
});

refresh();
