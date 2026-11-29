// SSH Term browser client: saved-server sidebar, tab bar, and one xterm.js
// terminal per tab, each bridged to an ssh process over /ws.

const FALLBACK_CELL_WIDTH = 9;
const FALLBACK_CELL_HEIGHT = 17;
const PANE_PADDING_PX = 12;
const RESIZE_DEBOUNCE_MS = 80;

const TERMINAL_OPTIONS = {
  cursorBlink: true,
  fontFamily: "ui-monospace, Menlo, Consolas, monospace",
  fontSize: 14,
  theme: { background: "#000000", foreground: "#e5e5e5" },
};

const serverList = document.getElementById("server-list");
const addForm = document.getElementById("add-form");
const formStatus = document.getElementById("form-status");
const tabBar = document.getElementById("tab-bar");
const terminalsBox = document.getElementById("terminals");
const placeholder = document.getElementById("placeholder");

const tabs = new Map();
let activeTabId = null;
let nextTabId = 1;

// ---------------------------------------------------------------------------
// Server list
// ---------------------------------------------------------------------------

function describeTarget(server) {
  const user = server.user ? `${server.user}@` : "";
  const port = server.port === 22 ? "" : `:${server.port}`;
  return `${user}${server.host}${port}`;
}

function showFormStatus(message, isError) {
  formStatus.textContent = message;
  formStatus.classList.toggle("error", isError);
}

async function requestJson(method, url, body) {
  const options = { method, headers: {} };
  if (body !== undefined) {
    options.headers["Content-Type"] = "application/json";
    options.body = JSON.stringify(body);
  }
  const res = await fetch(url, options);
  const payload = await res.json().catch(() => ({}));
  if (!res.ok) {
    throw new Error(payload.error || `${method} ${url}: HTTP ${res.status}`);
  }
  return payload;
}

function buildServerItem(server) {
  const item = document.createElement("li");
  item.title = `Open ssh ${describeTarget(server)}`;
  const text = document.createElement("div");
  text.className = "server-text";
  const name = document.createElement("div");
  name.className = "server-name";
  name.textContent = server.name;
  const target = document.createElement("div");
  target.className = "server-target";
  target.textContent = describeTarget(server);
  text.append(name, target);
  const remove = document.createElement("button");
  remove.className = "delete-btn";
  remove.title = "Delete saved server";
  remove.textContent = "\u{1F5D1}";
  remove.addEventListener("click", (event) => {
    event.stopPropagation();
    deleteServer(server);
  });
  item.append(text, remove);
  item.addEventListener("click", () => openTab(server));
  return item;
}

function renderServers(servers) {
  serverList.replaceChildren();
  if (servers.length === 0) {
    const empty = document.createElement("li");
    empty.className = "empty";
    empty.textContent = "No servers yet. Add one below.";
    serverList.append(empty);
    return;
  }
  for (const server of servers) {
    serverList.append(buildServerItem(server));
  }
}

async function loadServers() {
  try {
    renderServers(await requestJson("GET", "/api/servers"));
  } catch (err) {
    showFormStatus(`Could not load servers: ${err.message}`, true);
  }
}

async function addServer(event) {
  event.preventDefault();
  const data = Object.fromEntries(new FormData(addForm));
  try {
    const server = await requestJson("POST", "/api/servers", data);
    addForm.reset();
    showFormStatus(`Added ${server.name}`, false);
    await loadServers();
  } catch (err) {
    showFormStatus(err.message, true);
  }
}

async function deleteServer(server) {
  if (!window.confirm(`Delete saved server "${server.name}"?`)) {
    return;
  }
  try {
    await requestJson("DELETE", `/api/servers/${server.id}`);
    showFormStatus(`Deleted ${server.name}`, false);
    await loadServers();
  } catch (err) {
    showFormStatus(err.message, true);
  }
}

// ---------------------------------------------------------------------------
// Terminal sizing
// ---------------------------------------------------------------------------

// xterm.js 4 exposes measured cell size only on its internal render
// service; the official fit addon reads the same field.
function measureCell(term) {
  const dims = term._core && term._core._renderService
    && term._core._renderService.dimensions;
  if (dims && dims.actualCellWidth && dims.actualCellHeight) {
    return { width: dims.actualCellWidth, height: dims.actualCellHeight };
  }
  return { width: FALLBACK_CELL_WIDTH, height: FALLBACK_CELL_HEIGHT };
}

function fitTerminal(tab) {
  const cell = measureCell(tab.term);
  const width = tab.pane.clientWidth - PANE_PADDING_PX;
  const height = tab.pane.clientHeight - PANE_PADDING_PX;
  const cols = Math.max(2, Math.floor(width / cell.width));
  const rows = Math.max(1, Math.floor(height / cell.height));
  if (cols !== tab.term.cols || rows !== tab.term.rows) {
    tab.term.resize(cols, rows);
  }
}

function sendMessage(tab, message) {
  if (tab.socket.readyState === WebSocket.OPEN) {
    tab.socket.send(JSON.stringify(message));
  }
}

function fitActiveTab() {
  const tab = tabs.get(activeTabId);
  if (!tab) {
    return;
  }
  fitTerminal(tab);
  sendMessage(tab, { t: "resize", cols: tab.term.cols, rows: tab.term.rows });
}

// ---------------------------------------------------------------------------
// Tabs
// ---------------------------------------------------------------------------

function findTabForServer(server) {
  for (const tab of tabs.values()) {
    if (tab.server.id === server.id && !tab.ended) {
      return tab;
    }
  }
  return null;
}

function activateTab(tabId) {
  activeTabId = tabId;
  for (const [id, tab] of tabs) {
    tab.button.classList.toggle("active", id === tabId);
    tab.pane.classList.toggle("active", id === tabId);
  }
  placeholder.hidden = tabs.size > 0;
  const tab = tabs.get(tabId);
  if (tab) {
    fitActiveTab();
    tab.term.focus();
  }
}

function closeTab(tabId) {
  const tab = tabs.get(tabId);
  if (!tab) {
    return;
  }
  tab.socket.close();
  tab.term.dispose();
  tab.button.remove();
  tab.pane.remove();
  tabs.delete(tabId);
  const remaining = [...tabs.keys()];
  activateTab(remaining.length ? remaining[remaining.length - 1] : null);
}

function buildTabButton(tabId, server) {
  const button = document.createElement("div");
  button.className = "tab";
  const title = document.createElement("span");
  title.className = "tab-title";
  title.textContent = server.name;
  const close = document.createElement("button");
  close.className = "tab-close";
  close.title = "Close session";
  close.textContent = "×";
  close.addEventListener("click", (event) => {
    event.stopPropagation();
    closeTab(tabId);
  });
  button.append(title, close);
  button.addEventListener("click", () => activateTab(tabId));
  return button;
}

function markEnded(tab, message) {
  if (tab.ended) {
    return;
  }
  tab.ended = true;
  tab.button.classList.add("ended");
  tab.term.write(`\r\n\x1b[90m[${message}]\x1b[0m\r\n`);
}

function handleControl(tab, raw) {
  const message = JSON.parse(raw);
  if (message.t === "exit") {
    const detail = message.signal ? `signal ${message.signal}` : "";
    markEnded(tab, `session closed: exit ${message.code} ${detail}`.trim());
  } else if (message.t === "error") {
    tab.term.write(`\r\n\x1b[31merror: ${message.message}\x1b[0m\r\n`);
    markEnded(tab, "session failed to start");
  }
}

function connectSocket(tab) {
  const query = new URLSearchParams({
    id: tab.server.id,
    cols: tab.term.cols,
    rows: tab.term.rows,
  });
  const scheme = location.protocol === "https:" ? "wss" : "ws";
  const socket = new WebSocket(`${scheme}://${location.host}/ws?${query}`);
  socket.binaryType = "arraybuffer";
  // The tab may have been re-fitted while the socket was connecting.
  socket.addEventListener("open", () => {
    sendMessage(tab, { t: "resize", cols: tab.term.cols, rows: tab.term.rows });
  });
  socket.addEventListener("message", (event) => {
    if (typeof event.data === "string") {
      handleControl(tab, event.data);
      return;
    }
    tab.term.write(new Uint8Array(event.data));
  });
  socket.addEventListener("close", () => {
    markEnded(tab, "connection closed");
  });
  return socket;
}

function openTab(server) {
  const existing = findTabForServer(server);
  if (existing) {
    activateTab(existing.id);
    return;
  }
  const tabId = nextTabId++;
  const pane = document.createElement("div");
  pane.className = "terminal-pane active";
  terminalsBox.append(pane);
  const term = new window.Terminal(TERMINAL_OPTIONS);
  term.open(pane);
  const tab = { id: tabId, server, term, pane, ended: false };
  tab.button = buildTabButton(tabId, server);
  tabBar.append(tab.button);
  tabs.set(tabId, tab);
  fitTerminal(tab);
  tab.socket = connectSocket(tab);
  term.onData((data) => sendMessage(tab, { t: "in", d: data }));
  activateTab(tabId);
}

// ---------------------------------------------------------------------------
// Startup
// ---------------------------------------------------------------------------

let resizeTimer = null;
window.addEventListener("resize", () => {
  clearTimeout(resizeTimer);
  resizeTimer = setTimeout(fitActiveTab, RESIZE_DEBOUNCE_MS);
});
addForm.addEventListener("submit", addServer);
loadServers();
