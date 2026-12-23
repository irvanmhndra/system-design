const $ = (id) => document.getElementById(id);
const number = new Intl.NumberFormat("en-US");
const accounts = Array.from({ length: 30 }, (_, i) => `A${String(i).padStart(2, "0")}`);
const failpoints = { after_votes: "after the votes, before deciding", after_decision: "right after writing the decision", mid_commit: "between telling the two shards", saga_after_debit: "in a saga, after the debit" };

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

function list(items, empty) {
  return items.length ? element("ul", "", ...items.map((item) => element("li", "", ...[item].flat()))) : element("p", "empty", empty);
}

const amount = (value) => (value > 0 ? "+" : "") + number.format(value);

function shardCard(shard, index) {
  if (!shard) return element("section", "", element("h2", "", `Shard ${index}`, element("span", "state down", "no answer")), element("p", "empty", "Dead or frozen. Two-phase transfers that need it abort; sagas wait for it."));
  const cells = Object.entries(shard.balances).map(([account, balance]) => {
    const tx = shard.locks[account];
    const cell = element("div", `account${tx ? " locked" : ""}${shard.closed.includes(account) ? " closed" : ""}`, account, element("b", "", number.format(balance)));
    cell.title = tx ? `locked by ${tx}` : shard.closed.includes(account) ? "closed" : "";
    return cell;
  });
  const promises = shard.prepared.map((p) => [
    `${p.tx}: ${p.ops.map(([account, value]) => `${account} ${value ? amount(value) : "read"}`).join(", ")} · ${p.age} s `,
    p.age >= 1.5 ? element("span", "doubt", "in doubt") : element("span", "dim", "promised"),
  ]);
  return element("section", "", element("h2", "", `Shard ${index}`, element("span", "state up", "up")),
    element("div", "accounts", ...cells), element("h3", "", "Promises (prepared)"), list(promises, "None."));
}

function coordinatorCard(c) {
  const state = $("coordinator-state");
  if (!c) {
    state.className = "state down";
    state.textContent = "no answer";
    $("coordinator").replaceChildren(element("p", "", "It is down. Shards that promised wait for it with the accounts locked; bin/cluster starts it again in 2 s."));
    return;
  }
  state.className = "state up";
  state.textContent = c.armed ? `dies ${failpoints[c.armed]}` : "up";
  if (document.activeElement !== $("failpoint")) $("failpoint").value = c.armed ?? "";
  const running = c.running.map((t) => `${t.tx} · ${t.phase} · ${t.age} s`);
  const sagas = c.sagas.map((s) => `${s.id}: ${s.from} → ${s.to} ${number.format(s.amount)} · ${s.step ?? "starting"}`);
  const recent = c.recent.map((r) => [`${r.id} (${r.mode === "2pc" ? "2PC" : "saga"}) `, element("span", ["committed", "done"].includes(r.status) ? "good" : "bad", r.status), r.reason ? ` · ${r.reason}` : ""]);
  $("coordinator").replaceChildren(
    element("h3", "", "Two-phase transactions now"), list(running, "None."),
    element("h3", "", "Sagas now"), list(sagas, "None."),
    ...(c.pending.length ? [element("h3", "", "Shards still to tell"), list(c.pending, "")] : []),
    element("h3", "", "Last answers"), list(recent, "Nothing yet. Move some money."));
}

async function act(button, work) {
  button.disabled = true;
  try { await work(); await refreshOnce(); } catch (error) { $("result").textContent = error.message; }
  button.disabled = false;
}

async function refreshOnce() {
  try {
    const { coordinator, shards } = await call("/state");
    coordinatorCard(coordinator);
    $("shards").replaceChildren(...shards.map(shardCard));
    const up = shards.filter(Boolean);
    const sum = up.reduce((all, shard) => all + Object.values(shard.balances).reduce((a, b) => a + b, 0), 0);
    $("summary").textContent = up.length === 3 ? `Sum of the balances as the shards show them now: ${number.format(sum)} of 30,000. Not one moment: Audit is.` : `${3 - up.length} shard${up.length === 2 ? "" : "s"} not answering.`;
    $("error").textContent = "";
  } catch (error) { $("error").textContent = error.message; }
}

async function refresh() {
  if (!document.hidden) await refreshOnce();
  setTimeout(refresh, 500);
}

const form = $("transfer");
for (const [name, start] of [["from", "A01"], ["to", "A02"]]) {
  form[name].append(...accounts.map((account) => Object.assign(element("option", "", account), { value: account })));
  form[name].value = start;
}
$("arm").addEventListener("click", () => act($("arm"), () => call("/failpoint", { at: $("failpoint").value || null })));
form.addEventListener("submit", (event) => {
  event.preventDefault();
  $("result").textContent = "";
  act(form.send, async () => {
    const result = await call("/transfer", { mode: form.mode.value, from: form.from.value, to: form.to.value, amount: Number(form.amount.value) });
    $("result").textContent = `${result.status[0].toUpperCase()}${result.status.slice(1)}${result.reason ? `: ${result.reason}` : "."}`;
  });
});
form.audit.addEventListener("click", () => act(form.audit, async () => {
  const result = await call("/audit", {});
  $("result").textContent = result.status === "read" ? `Audit: ${number.format(result.sum)} in all, every account read at one moment.` : `Audit refused: ${result.reason}. Try again.`;
}));
refresh();
