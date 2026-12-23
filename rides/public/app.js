const $ = (id) => document.getElementById(id);
const number = new Intl.NumberFormat("en");
const colors = { "jakarta-west": "var(--west)", "jakarta-east": "var(--east)", bandung: "var(--bandung)", surabaya: "var(--surabaya)" };
const svg = "http://www.w3.org/2000/svg";
let picked = null;
let maps = [];

function element(tag, className, ...children) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  node.append(...children.flat().filter((child) => child !== null && child !== undefined));
  return node;
}

function draw(tag, attributes) {
  const node = document.createElementNS(svg, tag);
  for (const [name, value] of Object.entries(attributes)) node.setAttribute(name, value);
  return node;
}

async function call(path, body) {
  const response = await fetch(path, body ? { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) } : {});
  const answer = await response.json();
  if (!response.ok) throw new Error(answer.error || response.statusText);
  return answer;
}

async function act(button, work) {
  button.disabled = true;
  try {
    await work();
    $("error").textContent = "";
  } catch (error) {
    $("error").textContent = error.message;
  } finally {
    button.disabled = false;
  }
}

// One map per city: its big hexagons by shard, and a layer of drivers redrawn each time.
function buildMaps() {
  $("maps").replaceChildren(...maps.map((map) => {
    const [x, y, width, height] = map.box;
    // y grows north, the screen's grows down: flip it.
    const picture = draw("svg", { viewBox: `${x - 1} ${-(y + height) - 1} ${width + 2} ${height + 2}`, role: "img", "aria-label": `Map of ${map.city}` });
    for (const cell of map.cells) {
      const shape = draw("polygon", { class: "cell", points: cell.points.map(([px, py]) => `${px},${-py}`).join(" ") });
      shape.style.fill = colors[cell.shard];
      shape.style.stroke = colors[cell.shard];
      picture.append(shape);
    }
    const drivers = draw("g", { id: `drivers-${map.city}` });
    picture.append(drivers);
    const button = element("button", "quiet", "Ride here");
    button.addEventListener("click", () => act(button, async () => {
      const { id } = await call("/ride", { city: map.city });
      picked = id;
    }));
    const shards = [...new Set(map.cells.map((cell) => cell.shard))];
    const legend = element("span", "dim small", ...shards.map((shard, i) => {
      const name = element("b", "", shard);
      name.style.color = colors[shard];
      return [i ? " · " : "", name];
    }));
    return element("section", "", element("h2", "", element("span", "", map.city[0].toUpperCase() + map.city.slice(1), " ", legend), button), picture);
  }));
}

function drawDrivers(shards) {
  const byCity = Object.fromEntries(maps.map((map) => [map.city, []]));
  for (const shard of shards) {
    if (!shard.up) continue;
    const city = Object.keys(byCity).find((name) => shard.name.startsWith(name));
    byCity[city].push(...shard.drivers);
  }
  for (const [city, drivers] of Object.entries(byCity)) {
    $(`drivers-${city}`).replaceChildren(...drivers.map(([x, y, state, id]) => {
      const dot = draw("circle", { cx: x, cy: -y, r: city === "jakarta" ? 0.45 : 0.3 });
      dot.style.fill = `var(--${state})`;
      dot.append(draw("title", {}));
      dot.firstChild.textContent = `${id}: ${state}`;
      return dot;
    }));
  }
}

const statusClass = { completed: "good", no_driver: "warn", driver_lost: "bad", failed: "bad" };

function trips(engine) {
  if (!engine) return $("trips").replaceChildren(element("li", "empty", "The engine doesn't answer. Workers wait; nothing is lost."));
  if (!engine.flows.length) return $("trips").replaceChildren(element("li", "empty", "No trips yet. Press Ride here, or run bin/phones."));
  $("trips").replaceChildren(...engine.flows.map((flow) => {
    const status = flow.closed ? element("span", statusClass[flow.result?.status] ?? "", flow.result?.status ?? "ended") : element("span", "dim", `${flow.last.replaceAll("_", " ")} · ${flow.events} events`);
    const item = element("li", flow.id === picked ? "picked" : "", element("span", "", flow.id, element("span", "dim", ` ${flow.input.city ?? ""}`), flow.problem ? element("span", "bad", ` stuck: ${flow.problem}`) : null), status);
    item.dataset.id = flow.id;
    return item;
  }));
}

function describe(event) {
  switch (event.type) {
    case "activity_scheduled": return `do ${event.name}`;
    case "activity_completed": return `done: ${JSON.stringify(event.result)}`;
    case "activity_failed": return `failed: ${event.error}`;
    case "timer_started": return event.name ? `wait for ${event.name}` : "sleep";
    case "timer_fired": return "time is up";
    case "timer_cancelled": return "stop waiting";
    case "signal": return `signal ${event.name} ${JSON.stringify(event.data)}`;
    case "completed": return `ended: ${JSON.stringify(event.result)}`;
    default: return event.type;
  }
}

async function history() {
  $("picked").textContent = picked ?? "";
  if (!picked) return $("history").replaceChildren(element("li", "empty", "Pick a trip."));
  try {
    const flow = await call(`/flow?id=${encodeURIComponent(picked)}`);
    const start = flow.history[0].at;
    $("history").replaceChildren(...flow.history.map((event) => element("li", "", element("span", "when", `${(event.at - start).toFixed(1)} s`), element("span", event.type === "completed" ? "good" : "", event.seq ? `${event.seq}. ` : "", describe(event)))));
  } catch (error) {
    $("history").replaceChildren(element("li", "empty", error.message));
  }
}

// Rows that stay put, so a click is never lost to a refresh in the middle of it.
const workerRows = new Map();

function workers(engine) {
  const list = engine?.workers ?? [];
  for (const [name, row] of workerRows) if (!list.some((worker) => worker.name === name)) { row.item.remove(); workerRows.delete(name); }
  for (const worker of list) {
    let row = workerRows.get(worker.name);
    if (!row) {
      row = { badge: element("span", "state"), facts: element("span", "dim"), kill: element("button", "quiet", "Kill") };
      row.item = element("li", "line", element("span", "", element("b", "", worker.name), " ", row.badge, row.facts), row.kill);
      row.kill.addEventListener("click", () => act(row.kill, () => call("/kill", { worker: worker.name })));
      workerRows.set(worker.name, row);
    }
    row.badge.className = `state ${worker.alive ? "up" : "down"}`;
    row.badge.textContent = worker.alive ? "up" : "silent";
    row.facts.textContent = ` ${number.format(worker.decisions)} decisions, ${number.format(worker.activities)} activities`;
    row.kill.disabled = !worker.alive;
  }
  $("workers").replaceChildren(...(workerRows.size ? [...workerRows.values()].map((row) => row.item) : [element("li", "empty", engine ? "None asked for work yet." : "Unknown while the engine is down.")]));
}

function shards(list) {
  $("shards").replaceChildren(...list.map((shard) => {
    const name = element("b", "", shard.name);
    name.style.color = colors[shard.name];
    const facts = shard.up ? element("span", "dim", `${shard.drivers.length} drivers here, ${shard.homes} at home, ${shard.offers} offers`) : element("span", "dim", "dead or frozen: phones skip it, its trips wait");
    return element("li", "line", element("span", "", name, " ", facts), element("span", `state ${shard.up ? "up" : "down"}`, shard.up ? "up" : "no answer"));
  }));
}

function wallet(ledger) {
  if (!ledger) return $("wallet").replaceChildren(element("p", "bad", "No answer. Trips that end now wait to be charged."));
  const charges = ledger.charges.slice(0, 6).map((charge) => element("li", "line", element("span", "", charge.key), element("span", "", number.format(charge.amount))));
  $("wallet").replaceChildren(
    element("p", "", element("span", "big", `Rp ${number.format(ledger.total)}`), element("span", "dim", ` from ${number.format(ledger.count)} trips, each charged once`)),
    element("ul", "", charges.length ? charges : element("li", "empty", "Nothing charged yet.")));
}

async function refresh() {
  try {
    const { engine, shards: list, wallet: ledger } = await call("/state");
    const results = engine?.results ?? {};
    $("summary").textContent = engine ? `${engine.open} trips going on · ${number.format(results.completed ?? 0)} completed · ${results.no_driver ?? 0} without a driver · ${results.driver_lost ?? 0} lost · ${engine.expired.decisions + engine.expired.activities} leases ran out` : "The engine doesn't answer.";
    drawDrivers(list);
    trips(engine);
    workers(engine);
    shards(list);
    wallet(ledger);
    await history();
    if (!$("error").dataset.kept) $("error").textContent = "";
  } catch (error) {
    $("error").textContent = `The page's server doesn't answer: ${error.message}`;
  }
}

// One listener for the whole list, on pointerdown: the rows are redrawn every second.
$("trips").addEventListener("pointerdown", (event) => {
  const item = event.target.closest("li[data-id]");
  if (!item) return;
  picked = item.dataset.id;
  for (const row of $("trips").children) row.classList.toggle("picked", row === item);
  history();
});

(async () => {
  maps = await call("/maps");
  buildMaps();
  await refresh();
  setInterval(refresh, 1000);
})();
