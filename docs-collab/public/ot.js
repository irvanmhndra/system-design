// The browser's half of app/services/ot.rb. Both sides must give exactly the
// same result: spec/js_spec.rb checks that with random operations.

// Code points, not UTF-16 units: "🥚".length is 2, chars("🥚").length is 1.
export const chars = (text) => Array.from(text);
const size = (op) => (typeof op === "string" ? chars(op).length : Math.abs(op));
const isInsert = (op) => typeof op === "string";

export function build(ops) {
  const result = [];
  for (const op of ops) {
    if (op === 0 || op === "") continue;
    const last = result.at(-1);
    const same = isInsert(op) ? isInsert(last) : typeof last === "number" && last > 0 === op > 0;
    if (same) result[result.length - 1] = last + op;
    else result.push(op);
  }
  return result;
}

export function apply(text, ops) {
  const from = chars(text);
  let position = 0;
  let result = "";
  for (const op of ops) {
    if (isInsert(op)) {
      result += op;
    } else {
      if (op > 0) result += from.slice(position, position + op).join("");
      position += Math.abs(op);
    }
  }
  if (position !== from.length) throw new Error(`operation is for ${position} characters, the text has ${from.length}`);
  return result;
}

const useUp = (list, amount) => {
  const left = Math.abs(list[0]) - amount;
  if (left === 0) list.shift();
  else list[0] = list[0] > 0 ? left : -left;
};

// text + first + second' == text + second + first'. `first` wins a tie.
export function transform(first, second) {
  const a = [...first];
  const b = [...second];
  const newFirst = [];
  const newSecond = [];
  while (a.length || b.length) {
    if (isInsert(a[0])) {
      newFirst.push(a[0]);
      newSecond.push(size(a.shift()));
      continue;
    }
    if (isInsert(b[0])) {
      newFirst.push(size(b[0]));
      newSecond.push(b.shift());
      continue;
    }
    if (!a.length || !b.length) throw new Error("operations are for different texts");
    const amount = Math.min(Math.abs(a[0]), Math.abs(b[0]));
    if (a[0] > 0 && b[0] > 0) {
      newFirst.push(amount);
      newSecond.push(amount);
    } else if (b[0] > 0) {
      newFirst.push(-amount);
    } else if (a[0] > 0) {
      newSecond.push(-amount);
    }
    useUp(a, amount);
    useUp(b, amount);
  }
  return [build(newFirst), build(newSecond)];
}

// Two changes, one after the other, as a single one. Only the browser needs
// this: what you type while waiting for the server is sent as one change.
export function compose(first, second) {
  const a = [...first];
  const b = [...second];
  const result = [];
  while (a.length || b.length) {
    if (typeof a[0] === "number" && a[0] < 0) {
      result.push(a.shift());
      continue;
    }
    if (isInsert(b[0])) {
      result.push(b.shift());
      continue;
    }
    if (!a.length || !b.length) throw new Error("operations don't follow each other");
    const amount = Math.min(size(a[0]), size(b[0]));
    if (isInsert(a[0])) {
      const text = chars(a[0]);
      if (b[0] > 0) result.push(text.slice(0, amount).join(""));
      a[0] = text.slice(amount).join("");
      if (!a[0]) a.shift();
    } else {
      result.push(b[0] > 0 ? amount : -amount);
      useUp(a, amount);
    }
    useUp(b, amount);
  }
  return build(result);
}

export function diff(from, to) {
  const a = chars(from);
  const b = chars(to);
  const shorter = Math.min(a.length, b.length);
  let start = 0;
  while (start < shorter && a[start] === b[start]) start++;
  let tail = 0;
  while (tail < shorter - start && a[a.length - 1 - tail] === b[b.length - 1 - tail]) tail++;
  return build([start, -(a.length - start - tail), b.slice(start, b.length - tail).join(""), tail]);
}

// Where a cursor ends up after somebody else's change.
export function movePosition(position, ops) {
  let at = 0;
  let moved = position;
  for (const op of ops) {
    if (at > position) break;
    if (isInsert(op)) {
      if (at < position) moved += size(op);
    } else {
      if (op < 0) moved -= Math.min(-op, position - at);
      at += Math.abs(op);
    }
  }
  return moved;
}
