// Several "people" type random things into one document at the same time,
// through the running server, with connections dropping and requests sent twice.
// At the end everyone must have the same text: node script/fuzz.mjs [people] [seconds]
import { Connection } from "../public/client.js";
import { chars, diff } from "../public/ot.js";

const [people = 5, seconds = 10] = process.argv.slice(2).map(Number);
const baseUrl = process.env.API_URL || "http://localhost:8109";
const json = async (path, options) => (await fetch(baseUrl + path, options)).json();
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const pick = (list) => list[Math.floor(Math.random() * list.length)];

const { token } = await json("/dev/token/ana");
const { id } = await json("/v1/documents", {
  method: "POST", body: JSON.stringify({ title: `Fuzz ${new Date().toISOString()}` }), headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
});

let sentTwice = 0;
let dropped = 0;
const connections = await Promise.all(Array.from({ length: people }, async () => {
  const connection = new Connection({ baseUrl, token, documentId: id, clientId: crypto.randomUUID() });
  // The answer gets lost now and then: the client must send the change again.
  const request = connection.request.bind(connection);
  connection.request = async (path, body) => {
    const answer = await request(path, body);
    if (body && Math.random() < 0.1) {
      sentTwice++;
      throw new Error("answer lost");
    }
    return answer;
  };
  await connection.open();
  return connection;
}));

let edits = 0;
const end = Date.now() + seconds * 1000;
await Promise.all(connections.map(async (connection) => {
  while (Date.now() < end) {
    const text = chars(connection.client.content);
    const at = Math.floor(Math.random() * (text.length + 1));
    const next = [...text];
    if (Math.random() < 0.35 && text.length > 5) next.splice(at, 1 + Math.floor(Math.random() * 5));
    else next.splice(at, 0, ...chars(pick(["a", "hello ", "🥚", "é", "\n", "👩‍🍳 cooks", "x".repeat(20)])));
    const ops = diff(connection.client.content, next.join(""));
    if (ops.some((op) => typeof op === "string" || op < 0)) {
      connection.edit(ops);
      edits++;
    }
    if (Math.random() < 0.02) {
      dropped++;
      connection.setOffline(true);
      setTimeout(() => connection.setOffline(false), 500 + Math.random() * 1000);
    }
    await sleep(Math.random() * 80);
  }
}));

const deadline = Date.now() + 20_000;
const settled = () => connections.every(({ client }) => client.saved && client.revision === Math.max(...connections.map((c) => c.client.revision)));
while (!settled() && Date.now() < deadline) await sleep(100);

const official = await json(`/v1/documents/${id}`, { headers: { Authorization: `Bearer ${token}` } });
const texts = new Set([official.content, ...connections.map(({ client }) => client.content)]);
connections.forEach((connection) => connection.close());
console.log(`${people} people, ${edits} edits as ${official.revision} operations, ${sentTwice} answers lost, ${dropped} times offline`);
console.log(texts.size === 1 && settled() ? `Everyone has the same ${chars(official.content).length} characters.` : `DIFFERENT TEXTS: ${texts.size}`);
process.exit(texts.size === 1 && settled() ? 0 : 1);
