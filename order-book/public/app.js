const $ = (id) => document.getElementById(id);
const number = new Intl.NumberFormat("en-US");
const time = new Intl.DateTimeFormat("en-GB", { hour: "2-digit", minute: "2-digit", second: "2-digit" });
let symbol = "KOPI";
let token = localStorage.getItem("order-book.token");
let market = null;

async function call(method, path, body) {
  let response;
  try {
    response = await fetch(path, { method, headers: token ? { Authorization: `Bearer ${token}` } : {}, body: body && JSON.stringify(body) });
  } catch {
    throw Object.assign(new Error("The exchange doesn't answer."), { again: true });
  }
  const data = await response.json();
  if (!response.ok) throw Object.assign(new Error(data.error.message), { status: response.status, again: response.status >= 500 });
  return data;
}

// An order may be done although the answer got lost. With the same client_id,
// asking again finds out and never makes a second one.
async function send(order) {
  const body = { ...order, client_id: crypto.randomUUID() };
  for (let tries = 1; ; tries += 1) {
    try { return await call("POST", "/v1/orders", body); } catch (error) {
      if (!error.again || tries === 10) throw error;
      $("result").textContent = "No answer. Asking again…";
      await new Promise((done) => setTimeout(done, 1000));
    }
  }
}

const cell = (text, name) => Object.assign(document.createElement("td"), { textContent: text, className: name ?? "" });
const row = (...cells) => { const tr = document.createElement("tr"); tr.append(...cells); return tr; };

function level([price, quantity, orders], most, side) {
  const tr = row(cell(number.format(price)), cell(number.format(quantity)), cell(orders));
  tr.dataset.price = price;
  tr.style.background = `linear-gradient(to left, var(--${side}-bar) ${(quantity / most) * 100}%, transparent 0)`;
  return tr;
}

function show() {
  const { buy, sell, trades } = market;
  const most = Math.max(1, ...buy.map((l) => l[1]), ...sell.map((l) => l[1]));
  $("sell").replaceChildren(...sell.slice(0, 8).reverse().map((l) => level(l, most, "sell")));
  $("buy").replaceChildren(...buy.slice(0, 8).map((l) => level(l, most, "buy")));
  $("gap").querySelector("td").textContent = buy.length && sell.length ? `${number.format(sell[0][0] - buy[0][0])} between them` : buy.length || sell.length ? "Only one side" : "No orders. Send the first, or start bin/traders.";
  $("trades").replaceChildren(...trades.slice(-10).reverse().map((t) => row(cell(number.format(t.price), t.taker), cell(number.format(t.quantity)), cell(time.format(t.at)))));
  $("last").textContent = trades.length ? `Last price Rp ${number.format(trades.at(-1).price)}` : "No trades yet";
  draw(trades);
}

function draw(trades) {
  const canvas = $("chart");
  const ratio = window.devicePixelRatio || 1;
  const { clientWidth: width, clientHeight: height } = canvas;
  canvas.width = width * ratio;
  canvas.height = height * ratio;
  if (trades.length < 2) return;
  const c = canvas.getContext("2d");
  c.scale(ratio, ratio);
  const prices = trades.map((t) => t.price);
  const [low, high] = [Math.min(...prices), Math.max(...prices)];
  const style = getComputedStyle(document.documentElement);
  c.strokeStyle = style.getPropertyValue("--accent");
  c.lineWidth = 2;
  c.beginPath();
  prices.forEach((price, i) => c.lineTo((i / (prices.length - 1)) * width, height - 8 - ((price - low) / (high - low || 1)) * (height - 16)));
  c.stroke();
}

async function refreshAccount() {
  $("join").hidden = Boolean(token);
  $("account").hidden = !token;
  if (!token) return;
  try {
    const { cash, shares, orders } = await call("GET", "/v1/account");
    const held = (h) => (h.held ? ` (+${number.format(h.held)} held)` : "");
    $("balance").textContent = `Rp ${number.format(cash.free)}${held(cash)} · ${number.format(shares[symbol].free)} ${symbol}${held(shares[symbol])}`;
    // Only when something changed: a button that is replaced can't be clicked.
    const key = JSON.stringify(orders);
    if ($("orders").dataset.key === key) return;
    $("orders").dataset.key = key;
    $("orders").replaceChildren(...orders.map((order) => {
      const li = document.createElement("li");
      const text = document.createElement("span");
      text.textContent = `${order.side === "buy" ? "Buy" : "Sell"} ${order.symbol}: ${order.filled} of ${order.quantity} at ${number.format(order.price)}`;
      const button = Object.assign(document.createElement("button"), { textContent: "Cancel" });
      button.addEventListener("click", async () => {
        button.disabled = true;
        try { await call("DELETE", `/v1/orders/${order.id}`); } catch (error) { $("result").textContent = error.message; button.disabled = false; }
        refreshAccount();
      });
      li.append(text, button);
      return li;
    }));
    if (!orders.length) $("orders").replaceChildren(Object.assign(document.createElement("li"), { textContent: "None" }));
  } catch (error) {
    if (error.status !== 401) throw error;
    token = null; // the exchange began anew
    localStorage.removeItem("order-book.token");
    refreshAccount();
  }
}

async function refresh() {
  try {
    if (!document.hidden) {
      const wanted = symbol;
      const next = await call("GET", `/v1/market/${wanted}`);
      if (wanted === symbol) { market = next; show(); }
      await refreshAccount();
      $("error").textContent = "";
    }
  } catch (error) { $("error").textContent = error.message; }
  setTimeout(refresh, 400);
}

$("join").addEventListener("submit", async (event) => {
  event.preventDefault();
  try {
    token = (await call("POST", "/v1/accounts", { name: "You" })).token;
    localStorage.setItem("order-book.token", token);
    await refreshAccount();
  } catch (error) { $("error").textContent = error.message; }
});

const form = $("order");
const market_kind = () => { form.price.disabled = form.kind.value === "market"; };
form.kind.addEventListener("change", market_kind);
form.addEventListener("submit", async (event) => {
  event.preventDefault();
  const button = form.querySelector("button");
  const whole = (text) => (/^\d{1,12}$/.test(text.trim()) ? Number(text) : null);
  const kind = form.kind.value;
  const order = { symbol, side: form.side.value, kind, price: kind === "market" ? null : whole(form.price.value), quantity: whole(form.quantity.value) };
  button.disabled = true;
  $("result").textContent = "";
  try {
    const { order: made } = await send(order);
    const filled = made.filled ? `${number.format(made.filled)} of ${number.format(made.quantity)} traded at ${number.format(made.average_price)}` : "Nothing traded";
    $("result").textContent = `${filled}; ${{ open: made.filled ? "the rest waits in the book" : "it waits in the book", filled: "done", cancelled: made.filled ? "the rest is cancelled" : "it is cancelled" }[made.status]}.`;
    await refreshAccount();
  } catch (error) { $("result").textContent = error.message; }
  button.disabled = false;
});

// A tap on a price takes it over.
$("book").addEventListener("click", (event) => {
  const price = event.target.closest("tr")?.dataset.price;
  if (price) form.price.value = price;
});

for (const name of ["KOPI", "SATE", "BATIK"]) {
  const button = Object.assign(document.createElement("button"), { textContent: name });
  button.addEventListener("click", () => { symbol = name; form.price.value = ""; mark(); });
  $("symbols").append(button);
}
function mark() { for (const button of $("symbols").children) button.setAttribute("aria-pressed", button.textContent === symbol); }
mark();
market_kind();
refresh();
