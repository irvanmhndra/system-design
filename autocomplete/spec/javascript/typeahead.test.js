const test = require("node:test");
const assert = require("node:assert");
const Typeahead = require("../../public/typeahead.js");

const tick = () => new Promise((resolve) => setImmediate(resolve));

function setup(t) {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  const asked = {}, shown = [];
  let history = [];
  const box = new Typeahead({
    fetchHistory: async () => { if (history instanceof Error) throw history; return history; },
    // Ignores the abort, as an answer that has already arrived does.
    fetchSuggestions: (q) => new Promise((resolve, reject) => (asked[q] = { answer: (suggestions, complete = true) => resolve({ suggestions, complete }), fail: () => reject(new Error("x")) })),
    show: (q, items) => shown.push([q, items.map((i) => i.text)]),
  });
  return { box, asked, shown, wait: (ms) => t.mock.timers.tick(ms), setHistory: (h) => (history = h) };
}

test("fast typing is one request", (t) => {
  const { box, asked, wait } = setup(t);
  for (const q of ["c", "co", "cof"]) { box.type(q); wait(50); }
  wait(80);
  assert.deepEqual(Object.keys(asked), ["cof"]);
});

test("an old answer never replaces a newer one", async (t) => {
  const { box, asked, shown, wait } = setup(t);
  box.type("c"); wait(80);
  box.type("co"); wait(80);
  asked.co.answer(["coffee"]); await tick();
  asked.c.answer(["car"]); await tick();
  assert.deepEqual(shown, [["co", ["coffee"]]]);
});

test("after a search, an answer on its way doesn't open the list again", async (t) => {
  const { box, asked, shown, wait } = setup(t);
  box.type("c"); wait(80);
  box.cancel();
  asked.c.answer(["car"]); await tick();
  assert.deepEqual(shown, []);
});

test("remembers complete answers for a while, not half ones", async (t) => {
  const { box, asked, shown, wait } = setup(t);
  box.type("c"); wait(80); asked.c.answer(["car"]); await tick();
  delete asked.c;
  box.type("c");
  assert.equal(shown.length, 2);
  wait(80);
  assert.equal(asked.c, undefined);
  wait(31_000); box.type("c"); wait(80);
  assert.ok(asked.c);
  box.type("t"); wait(80); asked.t.answer(["tea"], false); await tick();
  delete asked.t; box.type("t"); wait(80);
  assert.ok(asked.t);
});

test("shows what there is when one of the two fails", async (t) => {
  const { box, asked, shown, wait, setHistory } = setup(t);
  setHistory(["cake"]);
  box.type("c"); wait(80); asked.c.fail(); await tick();
  setHistory(new Error("x"));
  box.type("ca"); wait(80); asked.ca.answer(["car"]); await tick();
  assert.deepEqual(shown, [["c", ["cake"]], ["ca", ["car"]]]);
});

test("puts a few of one's own first, and nothing twice", () => {
  const items = Typeahead.merge(["a", "b", "c", "d"], ["d", "b", "e"], 6);
  assert.deepEqual(items.map((i) => i.text), ["a", "b", "c", "d", "e"]);
  assert.deepEqual(items.map((i) => i.mine), [true, true, true, false, false]);
});
