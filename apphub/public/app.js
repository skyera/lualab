// App Hub page: shows every app and lets you start, stop and open it.

// The apps started here only listen on this address of the hub's computer,
// which "localhost" may not lead to. Other computers use the address that the
// hub was opened with.
const LOCAL_ADDRESS = "127.0.0.1";
const IS_LOCAL = ["localhost", LOCAL_ADDRESS].includes(location.hostname);
const APP_ADDRESS = IS_LOCAL ? LOCAL_ADDRESS : location.hostname;

const REFRESH_MS = 2000;
// While an app starts or stops, its state changes soon.
const BUSY_REFRESH_MS = 500;

const STATE_LABELS = {
  stopped: "Stopped",
  starting: "Starting...",
  running: "Running",
  stopping: "Stopping...",
  failed: "Failed",
  elsewhere: "Running, but not started here",
};

const byId = (id) => document.getElementById(id);

/** The card elements of each app, by app ID. */
const cards = new Map();
let refreshTimer = null;
let openLogId = null;
let hasConnectionError = false;

/** Create an element whose content is plain text, never markup. */
function createElement(tag, className, text = "") {
  const element = document.createElement(tag);
  element.className = className;
  element.textContent = text;
  return element;
}

async function fetchJson(url, options) {
  let response;
  try {
    response = await fetch(url, options);
  } catch {
    throw new Error("Cannot reach the hub. Is it still running?");
  }
  if (response.status === 401) {
    location.assign("/login");
  }
  const body = await response.json();
  if (!response.ok) {
    throw new Error(body.error);
  }
  return body;
}

/** Show a problem; "" hides it. A lost connection hides itself later. */
function showError(message, isConnection = false) {
  byId("error").textContent = message;
  byId("error").hidden = message === "";
  hasConnectionError = isConnection;
}

/** Start or stop an app, then show its new state. */
async function changeApp(action, app) {
  const card = cards.get(app.id);
  card.start.disabled = true;
  card.stop.disabled = true;
  try {
    await fetchJson(`/api/${action}?id=${app.id}`, {
      method: "POST",
      headers: { "X-App-Hub": "1" },
    });
    showError("");
  } catch (error) {
    showError(`${app.name}: ${error.message}`);
  }
  await refresh();
}

async function showLog(app) {
  openLogId = app.id;
  byId("log-title").textContent = `Output of ${app.name}`;
  byId("log-text").textContent = "";
  byId("log").showModal();
  await refreshLog();
}

/** Update the open log, and keep it at the end if it was there. */
async function refreshLog() {
  const id = openLogId;
  if (id === null) {
    return;
  }
  const { text } = await fetchJson(`/api/log?id=${id}`);
  const output = byId("log-text");
  const shown = text || "No output yet.";
  if (id !== openLogId || output.textContent === shown) {
    return;
  }
  const distance =
    output.scrollHeight - output.scrollTop - output.clientHeight;
  output.textContent = shown;
  if (distance < 20) {
    output.scrollTop = output.scrollHeight;
  }
}

function createButton(label, app, onClick) {
  const button = createElement("button", "", label);
  button.type = "button";
  button.setAttribute("aria-label", `${label} ${app.name}`);
  button.addEventListener("click", onClick);
  return button;
}

function createOpenLink(app) {
  const link = createElement("a", "open", "Open");
  link.href = `http://${APP_ADDRESS}:${app.port}/`;
  link.target = "_blank";
  link.rel = "noopener";
  link.setAttribute("aria-label", `Open ${app.name}`);
  return link;
}

function createTitle(app) {
  const title = createElement("div", "title");
  const icon = createElement("span", "icon", app.icon);
  icon.setAttribute("aria-hidden", "true");
  title.append(
    icon,
    createElement("h2", "", app.name),
    createElement("span", "port", app.port),
  );
  return title;
}

function createCard(app) {
  const card = {
    searchText: `${app.name} ${app.description} ${app.port}`.toLowerCase(),
    element: createElement("article", "card"),
    state: createElement("p", "state"),
    latest: createElement("p", "latest"),
    open: createOpenLink(app),
    start: createButton("Start", app, () => changeApp("start", app)),
    stop: createButton("Stop", app, () => changeApp("stop", app)),
    log: createButton("Output", app, () => showLog(app)),
  };
  const network = createElement("p", "network",
    "Other devices on your network can use it without a password");
  network.hidden = !app.is_open;
  const actions = createElement("div", "actions");
  actions.append(card.open, card.start, card.stop, card.log);
  card.element.append(
    createTitle(app),
    createElement("p", "description", app.description),
    network, card.state, card.latest, actions,
  );
  byId("apps").append(card.element);
  return card;
}

/** Update a card in place, so that it keeps the keyboard focus. */
function updateCard(app) {
  if (!cards.has(app.id)) {
    cards.set(app.id, createCard(app));
  }
  const card = cards.get(app.id);
  // The hub does not share apps that it has not started.
  const isUp = app.state === "running"
    || (app.state === "elsewhere" && (IS_LOCAL || app.is_open));
  const isOurs = app.state === "running" || app.state === "starting";
  const isDown = app.state === "stopped" || app.state === "failed";
  card.element.dataset.state = app.state;
  card.state.textContent = app.failure
    ? `Failed: ${app.failure}` : STATE_LABELS[app.state];
  card.latest.textContent = app.latest;
  card.latest.title = app.latest;
  card.latest.hidden = app.latest === ""
    || (app.state !== "starting" && app.state !== "failed");
  card.open.hidden = !isUp;
  card.start.hidden = !isDown;
  card.start.disabled = false;
  card.stop.hidden = !isOurs && app.state !== "stopping";
  card.stop.disabled = app.state === "stopping";
  card.log.hidden = app.latest === "";
}

function applyFilter() {
  const wanted = byId("search").value.trim().toLowerCase();
  let shownCount = 0;
  for (const card of cards.values()) {
    const isShown = card.searchText.includes(wanted);
    card.element.hidden = !isShown;
    shownCount += isShown ? 1 : 0;
  }
  byId("empty").hidden = shownCount > 0 || cards.size === 0;
}

function updateSummary(apps) {
  const isUp = (app) => app.state === "running" || app.state === "elsewhere";
  const text = `${apps.filter(isUp).length} of ${apps.length} running`;
  // Screen readers announce every change, so only write real ones.
  if (byId("summary").textContent !== text) {
    byId("summary").textContent = text;
  }
}

/** Load all states, and plan the next refresh. */
async function refresh() {
  clearTimeout(refreshTimer);
  let delay = REFRESH_MS;
  try {
    const { apps, can_log_out: canLogOut } = await fetchJson("/api/apps");
    byId("log-out").hidden = !canLogOut;
    apps.forEach(updateCard);
    updateSummary(apps);
    applyFilter();
    await refreshLog();
    const isBusy = ({ state }) => state === "starting" || state === "stopping";
    delay = apps.some(isBusy) ? BUSY_REFRESH_MS : REFRESH_MS;
    if (hasConnectionError) {
      showError("");
    }
  } catch (error) {
    showError(error.message, true);
  }
  clearTimeout(refreshTimer);
  if (!document.hidden) {
    refreshTimer = setTimeout(refresh, delay);
  }
}

byId("search").addEventListener("input", applyFilter);
byId("log").addEventListener("close", () => {
  openLogId = null;
});
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) {
    refresh();
  }
});
refresh();
