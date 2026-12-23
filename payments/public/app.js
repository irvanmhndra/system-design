const $ = (id) => document.getElementById(id);
let apiKey = localStorage.getItem("api_key"), shown = 20, timer;

class Refused extends Error {}

async function api(path, { method = "GET", body, key } = {}) {
  const headers = { "Content-Type": "application/json" };
  if (apiKey) headers.Authorization = `Bearer ${apiKey}`;
  if (key) headers["Idempotency-Key"] = key;
  const response = await fetch(`/v1/${path}`, { method, headers, body: body && JSON.stringify(body) });
  const answer = await response.json();
  if (response.status >= 500) throw new Error(answer.error?.message ?? `HTTP ${response.status}`);
  if (!response.ok) throw Object.assign(new Refused(answer.error.message), { status: response.status });
  return answer;
}

// One key for each thing somebody wants, made before the first attempt. When the
// connection breaks we don't know whether it happened, so we ask again with the
// same key, and it can't happen twice.
async function once(path, body) {
  const key = crypto.randomUUID();
  for (let attempt = 1; ; attempt++) {
    try { return await api(path, { method: "POST", body, key }); } catch (error) {
      if (error instanceof Refused || attempt === 5) throw error;
      await new Promise((resolve) => setTimeout(resolve, 500 * 2 ** attempt));
    }
  }
}

// Amounts travel as whole numbers. JPY has no decimals, the others have two.
const digits = (currency) => (currency === "JPY" ? 0 : 2);
const money = (amount, currency) => new Intl.NumberFormat("en", { style: "currency", currency, minimumFractionDigits: digits(currency), maximumFractionDigits: digits(currency) }).format(amount / 10 ** digits(currency));

// From text, digit by digit: 1.15 * 100 is 114.99999999999999.
function parseAmount(text, currency) {
  const match = text.trim().match(/^(\d{1,9})(?:\.(\d+))?$/), places = digits(currency), cents = match?.[2] ?? "";
  if (!match || cents.length > places) throw new Refused(places ? "Write the amount like 10 or 10.50" : `${currency} has no decimals`);
  return Number(match[1] + cents.padEnd(places, "0"));
}

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text != null) node.textContent = text;
  return node;
}

function say(text, bad = false) { $("message").textContent = text; $("message").className = bad ? "bad" : ""; }

// Runs what a button does, with the button off meanwhile.
async function during(button, action) {
  button.disabled = true;
  try { say(await action()); } catch (error) { say(error.message, true); }
  button.disabled = false;
  await refresh();
}

function item(what, badge, details, actions = []) {
  const row = element("div", "item"), text = element("div", "what"), buttons = element("div", "actions");
  text.append(element("span", "amount", what), " ", element("span", `badge ${badge}`, badge), element("div", "muted", details));
  for (const [label, action] of actions) {
    const button = element("button", "", label);
    button.onclick = () => during(button, action);
    buttons.append(button);
  }
  row.append(text, buttons);
  return row;
}

function paymentItem(p) {
  const left = p.captured_amount - p.refunded_amount - p.refund_pending_amount, notes = [new Date(p.created_at).toLocaleTimeString("en"), p.source];
  if (p.status === "captured" && p.captured_amount < p.amount) notes.push(`captured ${money(p.captured_amount, p.currency)}`);
  if (p.fee) notes.push(`fee ${money(p.fee, p.currency)}`);
  if (p.refunded_amount) notes.push(`refunded ${money(p.refunded_amount, p.currency)}`);
  if (p.refund_pending_amount) notes.push(`refund of ${money(p.refund_pending_amount, p.currency)} on its way`);
  if (p.pending_operation) notes.push(`${p.pending_operation}: waiting for the provider`);
  if (p.failure_code) notes.push(p.failure_code);
  const actions = [];
  if (p.status === "authorized" && !p.pending_operation) {
    actions.push(["Capture", async () => outcome("Capture", await once(`payments/${p.id}/capture`, {}), "captured")]);
    actions.push(["Cancel", async () => outcome("Cancellation", await once(`payments/${p.id}/void`, {}), "canceled")]);
  }
  if (left > 1) actions.push(["Refund half", () => refund(p, Math.floor(left / 2))]);
  if (left > 0) actions.push([left < p.captured_amount ? "Refund the rest" : "Refund", () => refund(p, left)]);
  return item(money(p.amount, p.currency), p.status, notes.join(" · "), actions);
}

function outcome(name, payment, wanted) {
  if (payment.pending_operation) return `${name}: the provider hasn't answered yet.`;
  if (payment.status !== wanted) throw new Refused(`${name} failed: ${payment.failure_code}`);
  return `${name} done.`;
}

async function refund(p, amount) {
  const { status, failure_code } = await once(`payments/${p.id}/refunds`, { amount });
  if (status === "failed") throw new Refused(`The refund failed: ${failure_code}`);
  return status === "pending" ? "Refund on its way: the provider hasn't answered yet." : `${money(amount, p.currency)} given back.`;
}

function fill(node, items, empty) { node.replaceChildren(...(items.length ? items : [element("p", "muted", empty)])); }

async function refresh() {
  clearTimeout(timer);
  $("join").hidden = !!apiKey;
  $("shop").hidden = $("leave").hidden = !apiKey;
  $("title").textContent = "Payments";
  if (!apiKey) return;
  const asked = apiKey;
  try {
    const [merchant, { balances }, { payments }, { payouts }] = await Promise.all([api("merchant"), api("balance"), api(`payments?limit=${Math.min(shown + 1, 100)}`), api("payouts?limit=5")]);
    if (asked !== apiKey) return;
    $("title").textContent = merchant.name;
    fill($("balances"), balances.flatMap((b) => {
      const pending = element("div", "", "Pending"), available = element("div", "", "Available");
      pending.append(element("b", "", money(b.pending, b.currency)));
      available.append(element("b", "", money(b.available, b.currency)));
      if (b.available > 0) {
        const button = element("button", "", "Pay out");
        button.onclick = () => during(button, async () => {
          const payout = await once("payouts", { amount: b.available, currency: b.currency });
          if (payout.status === "failed") throw new Refused(`The payout failed: ${payout.failure_code}`);
          return payout.status === "pending" ? "Payout on its way." : "Paid out.";
        });
        available.append(button);
      }
      return [pending, available];
    }), "Nothing yet. Take a payment below.");
    fill($("payments"), payments.slice(0, shown).map(paymentItem), "No payments yet.");
    $("more").hidden = payments.length <= shown || shown >= 100;
    fill($("payouts"), payouts.map((p) => item(money(p.amount, p.currency), p.status, [new Date(p.created_at).toLocaleTimeString("en"), p.failure_code].filter(Boolean).join(" · "))), "No payouts yet. Money becomes available a minute after a payment.");
  } catch (error) {
    if (error.status === 401) { leave(); return say("That account is gone. Open a new one.", true); }
    say(`Can't load: ${error.message}`, true);
  }
  clearTimeout(timer);
  timer = setTimeout(() => (document.hidden || document.querySelector(".item button:focus") ? (timer = setTimeout(refresh, 2000)) : refresh()), 2000);
}

function leave() { localStorage.removeItem("api_key"); apiKey = null; shown = 20; refresh(); }

$("join-form").onsubmit = (event) => {
  event.preventDefault();
  during(event.submitter, async () => {
    const merchant = await api("merchants", { method: "POST", body: { name: event.target.elements.name.value } });
    localStorage.setItem("api_key", (apiKey = merchant.api_key));
    return "";
  });
};
$("pay-form").onsubmit = (event) => {
  event.preventDefault();
  const { amount, currency, source, later } = event.target.elements;
  during(event.submitter, async () => {
    const p = await once("payments", { amount: parseAmount(amount.value, currency.value), currency: currency.value, source: source.value, capture: !later.checked });
    if (p.status === "failed") throw new Refused(`Payment failed: ${p.failure_code}`);
    return p.status === "processing" ? "The provider hasn't answered. We'll find out; nobody pays twice." : `Payment ${p.status}.`;
  });
};
$("more").onclick = () => { shown = Math.min(shown + 20, 100); refresh(); };
$("leave").onclick = () => { leave(); say(""); };
document.addEventListener("visibilitychange", () => document.hidden || refresh());
refresh();
