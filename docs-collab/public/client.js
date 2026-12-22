import { apply, compose, transform } from "./ot.js";

// One open document in one tab. Knows nothing about the page or the network, so
// script/fuzz.mjs can run the same code.
//
// Your typing shows up immediately. Three layers keep that honest:
//   1. what the server has confirmed (`revision`)
//   2. `inflight`: sent, no answer yet. Only one at a time
//   3. `buffer`: typed while waiting, sent as one change afterwards
// A change from somebody else has to be moved past 3 and 2 before it fits your text.
export class DocumentClient {
  constructor({ revision, content, clientId }) {
    Object.assign(this, { revision, content, clientId, seq: 0, inflight: null, buffer: null });
  }

  // I typed something.
  edit(ops) {
    this.content = apply(this.content, ops);
    this.buffer = this.buffer ? compose(this.buffer, ops) : ops;
  }

  // What to send now, or null. Asked again after a failure it returns the same
  // seq, so the server recognizes a change it already has.
  next() {
    if (!this.inflight && this.buffer) {
      this.inflight = { seq: ++this.seq, ops: this.buffer };
      this.buffer = null;
    }
    return this.inflight && { client_id: this.clientId, seq: this.inflight.seq, base_revision: this.revision, ops: this.inflight.ops };
  }

  // An official change. Returns:
  //   { gap: true }  we missed one before it, fetch first
  //   { ops }        somebody else's change, moved so that it fits our text
  //   {}             nothing to show: old news, or our own change confirmed
  receive(operation) {
    if (operation.revision <= this.revision) return {};
    if (operation.revision > this.revision + 1 || !operation.ops) return { gap: true };

    this.revision = operation.revision;
    if (operation.client_id === this.clientId && operation.seq === this.inflight?.seq) {
      this.inflight = null;
      return {};
    }
    let { ops } = operation;
    if (this.inflight) [ops, this.inflight.ops] = transform(ops, this.inflight.ops);
    if (this.buffer) [ops, this.buffer] = transform(ops, this.buffer);
    this.content = apply(this.content, ops);
    return { ops };
  }

  get saved() {
    return !this.inflight && !this.buffer;
  }
}

// Keeps a DocumentClient in touch with the server. `offline` pretends the cable is out.
export class Connection {
  constructor({ baseUrl, token, documentId, clientId, onChange = () => {}, onMessage = () => {}, onStatus = () => {} }) {
    Object.assign(this, { baseUrl, token, documentId, clientId, onChange, onMessage, onStatus, offline: false, busy: false, stopped: false });
  }

  async open() {
    const { revision, content, title, role } = await this.request("");
    this.client = new DocumentClient({ revision, content, clientId: this.clientId });
    this.listen();
    // A lost message is noticed when the next one comes. This is for when there is no next one.
    this.timer = setInterval(() => this.catchUp(), 5000);
    return { content, title, role };
  }

  close() {
    this.stopped = true;
    clearInterval(this.timer);
    clearTimeout(this.retry);
    this.socket?.close();
  }

  setOffline(offline) {
    this.offline = offline;
    if (offline) this.socket?.close();
    else this.listen();
  }

  edit(ops) {
    this.client.edit(ops);
    this.flush();
  }

  async flush() {
    if (this.busy || this.offline || this.stopped) return;
    const change = this.client.next();
    this.onStatus();
    if (!change) return;
    this.busy = true;
    let delay = 0;
    try {
      await this.receive(await this.request("/operations", change));
    } catch (error) {
      if (error.status && error.status < 500) return this.onStatus(error); // sending it again won't help
      delay = 1000;
    } finally {
      this.busy = false;
    }
    if (this.client.saved) this.onStatus();
    else this.retry = setTimeout(() => this.flush(), delay);
  }

  async receive(operation) {
    const { gap, ops } = this.client.receive(operation);
    if (gap) await this.catchUp();
    else if (ops) this.onChange(ops);
    this.onStatus();
  }

  async catchUp() {
    if (this.offline || this.stopped) return;
    try {
      for (;;) {
        const { operations, latest_revision } = await this.request(`/operations?since=${this.client.revision}`);
        for (const operation of operations) {
          const { ops } = this.client.receive(operation);
          if (ops) this.onChange(ops);
        }
        this.onStatus();
        if (!operations.length || this.client.revision >= latest_revision) return;
      }
    } catch {
      // the timer tries again
    }
  }

  async request(path, body) {
    if (this.offline) throw new Error("offline");
    const response = await fetch(`${this.baseUrl}/v1/documents/${this.documentId}${path}`, {
      method: body ? "POST" : "GET",
      headers: { Authorization: `Bearer ${this.token}`, "Content-Type": "application/json" },
      body: body && JSON.stringify(body),
    });
    const json = await response.json();
    if (!response.ok) throw Object.assign(new Error(json.error.message), { status: response.status });
    return json;
  }

  // Action Cable's protocol is small enough to speak without its library.
  listen() {
    if (this.offline || this.stopped) return;
    const identifier = JSON.stringify({ channel: "DocumentChannel", document_id: this.documentId, client_id: this.clientId, token: this.token });
    const socket = new WebSocket(`${this.baseUrl.replace(/^http/, "ws")}/cable`, ["actioncable-v1-json"]);
    this.socket = socket;
    this.say = (data) => {
      if (socket.readyState === WebSocket.OPEN) socket.send(JSON.stringify({ command: "message", identifier, data: JSON.stringify(data) }));
    };
    socket.onmessage = ({ data }) => {
      const { type, message } = JSON.parse(data);
      if (type === "welcome") socket.send(JSON.stringify({ command: "subscribe", identifier }));
      // Only now: a change between loading and subscribing would be missed otherwise.
      if (type === "confirm_subscription") this.catchUp().then(() => this.flush());
      if (type) return; // Action Cable's own: welcome, ping and so on
      if (message.type === "operation") this.receive(message);
      else this.onMessage(message);
    };
    socket.onclose = () => {
      // A random pause, so that a server restart isn't followed by everyone at once.
      if (this.socket === socket && !this.offline && !this.stopped) setTimeout(() => this.listen(), 500 + Math.random() * 2000);
    };
  }
}
