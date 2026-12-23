const $ = (id) => document.getElementById(id);
const CENTER = { lat: -6.2, lng: 106.82 };
const METERS = 111_195; // one degree of latitude
let world = { drivers: [], trips: [] };
let search = null; // { circles, drivers } around the pickup
let pickup = null;
let dropoff = null;
let trip = null;
let ended = false; // the trip on the screen is over; the next tap starts a new one
const shown = new Map(); // where a driver is drawn, between two answers

let token = localStorage.getItem("nearby.token");

async function call(method, path, body) {
  const headers = { "Content-Type": "application/json" };
  if (token) headers.Authorization = `Bearer ${token}`;
  let response;
  try {
    response = await fetch(path, { method, headers, body: body && JSON.stringify(body) });
  } catch {
    throw new Error("The server doesn't answer.");
  }
  const data = response.status === 204 ? null : await response.json();
  if (!response.ok) throw Object.assign(new Error(data.error.message), { status: response.status });
  return data;
}

// As a rider. The first time, and when the database was made new, with a new account.
async function asRider(method, path, body) {
  if (!token) await join();
  try {
    return await call(method, path, body);
  } catch (error) {
    if (error.status !== 401) throw error;
    await join();
    return call(method, path, body);
  }
}

async function join() {
  token = null;
  token = (await call("POST", "/v1/riders", { name: "You" })).token;
  localStorage.setItem("nearby.token", token);
}

const say = (error) => { $("error").textContent = error?.message ?? ""; };

// The map: 14 km wide or high, whichever is less.
function view() {
  const { clientWidth: width, clientHeight: height } = $("map");
  const scale = Math.min(width, height) / 14_000;
  const across = METERS * Math.cos((CENTER.lat * Math.PI) / 180);
  return {
    width, height,
    x: (lng) => width / 2 + (lng - CENTER.lng) * across * scale,
    y: (lat) => height / 2 - (lat - CENTER.lat) * METERS * scale,
    place: (x, y) => ({ lat: CENTER.lat - (y - height / 2) / scale / METERS, lng: CENTER.lng + (x - width / 2) / scale / across }),
  };
}

function draw() {
  const canvas = $("map");
  const ratio = window.devicePixelRatio || 1;
  const { width, height, x, y } = view();
  if (canvas.width !== Math.round(width * ratio) || canvas.height !== Math.round(height * ratio)) {
    canvas.width = Math.round(width * ratio);
    canvas.height = Math.round(height * ratio);
  }
  const c = canvas.getContext("2d");
  const style = getComputedStyle(document.documentElement);
  const color = (name) => style.getPropertyValue(`--${name}`);
  c.setTransform(ratio, 0, 0, ratio, 0, 0);
  c.clearRect(0, 0, width, height);
  const dot = (lat, lng, size, name) => {
    c.fillStyle = color(name);
    c.beginPath();
    c.arc(x(lng), y(lat), size, 0, 7);
    c.fill();
  };
  const line = (from, to, name) => {
    c.strokeStyle = color(name);
    c.beginPath();
    c.moveTo(x(from.lng), y(from.lat));
    c.lineTo(x(to.lng), y(to.lat));
    c.stroke();
  };

  if (search && $("cells").checked) {
    c.strokeStyle = color("accent");
    search.circles.forEach((boxes, i) => {
      c.globalAlpha = 1 / (i + 1);
      for (const [south, north, west, east] of boxes) c.strokeRect(x(west), y(north), x(east) - x(west), y(south) - y(north));
    });
    c.globalAlpha = 1;
    if (!trip) for (const driver of search.drivers) line(pickup, driver, "accent");
  }

  const present = new Set();
  for (const driver of world.drivers) {
    present.add(driver.id);
    const at = shown.get(driver.id) ?? { lat: driver.lat, lng: driver.lng };
    at.lat += (driver.lat - at.lat) * 0.1;
    at.lng += (driver.lng - at.lng) * 0.1;
    shown.set(driver.id, at);
    dot(at.lat, at.lng, 3.5, driver.free ? "free" : "busy");
  }
  for (const id of shown.keys()) if (!present.has(id)) shown.delete(id);
  for (const other of world.trips) if (["searching", "offered"].includes(other.status) && other.id !== trip?.id) dot(other.pickup_lat, other.pickup_lng, 4.5, "wait");

  if (pickup) {
    if (dropoff) { line(pickup, dropoff, "you"); dot(dropoff.lat, dropoff.lng, 4, "you"); }
    dot(pickup.lat, pickup.lng, 7, "you");
    const mine = trip && world.trips.find((other) => other.id === trip.id);
    const driver = mine && ["accepted", "riding"].includes(mine.status) && shown.get(mine.driver_id);
    if (driver) {
      line(driver, mine.status === "accepted" ? pickup : dropoff, "accent");
      dot(driver.lat, driver.lng, 8, "accent");
    }
  }
  requestAnimationFrame(draw);
}
requestAnimationFrame(draw);

const TEXT = {
  searching: () => "Looking for a driver…",
  offered: (t) => `Asking a driver ${t.pickup_meters} m away…`,
  accepted: (t) => `${t.driver.name} is coming.`,
  riding: (t) => `On the way with ${t.driver.name}.`,
  completed: () => "You are there. Tap the map for another ride.",
  cancelled: () => "Cancelled. Tap the map to start again.",
  no_driver: () => "Nobody was free. Tap the map to try again.",
};

function show() {
  $("order").disabled = !(pickup && dropoff) || Boolean(trip);
  $("cancel").hidden = !(trip && ["searching", "offered", "accepted"].includes(trip.status));
  if (trip) $("status").textContent = TEXT[trip.status](trip);
  else if (!pickup) $("status").textContent = "Tap the map where you want to be picked up.";
  else if (!dropoff) $("status").textContent = `${search ? `${search.drivers.length} nearest found, ${search.circles.flat().length} cells read. ` : ""}Now tap where you want to go.`;
  else $("status").textContent = "Ready.";
}

$("map").addEventListener("click", async (event) => {
  if (trip && !ended) return;
  say();
  if (ended || (pickup && dropoff)) { trip = null; ended = false; pickup = dropoff = search = null; }
  const place = view().place(event.offsetX, event.offsetY);
  if (pickup) dropoff = place;
  else {
    pickup = place;
    try {
      const result = await call("GET", `/v1/demo/search?lat=${place.lat}&lng=${place.lng}`);
      if (pickup === place) search = result;
    } catch (error) { say(error); }
  }
  show();
});

$("order").addEventListener("click", async () => {
  $("order").disabled = true;
  say();
  try { follow(await asRider("POST", "/v1/trips", { pickup, dropoff })); } catch (error) { say(error); }
  show();
});

$("cancel").addEventListener("click", async () => {
  say();
  try { follow(await asRider("POST", `/v1/trips/${trip.id}/cancel`)); } catch (error) { say(error); }
  show();
});

function follow(next) {
  trip = next;
  // The server may know of another trip, ordered in another tab.
  pickup = next.pickup;
  dropoff = next.dropoff;
  ended = ["completed", "cancelled", "no_driver"].includes(next.status);
  localStorage.setItem("nearby.trip", ended ? "" : next.id);
}

async function refresh() {
  try {
    if (!document.hidden) {
      world = await call("GET", "/v1/demo/world");
      const free = world.drivers.filter((driver) => driver.free).length;
      const waiting = world.trips.filter((other) => ["searching", "offered"].includes(other.status)).length;
      $("numbers").textContent = world.drivers.length ? `${world.drivers.length} drivers, ${free} free, ${waiting} riders waiting` : "No drivers. Start bin/cluster.";
      if (trip && !ended) {
        const id = trip.id;
        const next = await asRider("GET", `/v1/trips/${id}`);
        if (trip?.id === id && !ended) follow(next);
        show();
      }
      if (broken) { broken = false; say(); }
    }
  } catch (error) { broken = true; say(error); }
  setTimeout(refresh, 500);
}
let broken = false;

// After a reload, back to the trip.
(async () => {
  const id = token && localStorage.getItem("nearby.trip");
  if (id) { try { follow(await call("GET", `/v1/trips/${id}`)); } catch { localStorage.removeItem("nearby.trip"); } }
  show();
  refresh();
})();
