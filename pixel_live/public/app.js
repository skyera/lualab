const PALETTE = [
  "#020617", "#f8fafc", "#ef4444", "#f97316",
  "#facc15", "#22c55e", "#14b8a6", "#38bdf8",
  "#3b82f6", "#6366f1", "#a855f7", "#ec4899",
  "#fb7185", "#94a3b8", "#475569", "#78350f",
];

const CURSOR_THROTTLE_MS = 35;

const canvas = document.getElementById("board");
const ctx = canvas.getContext("2d");
const paletteEl = document.getElementById("palette");
const cursorsEl = document.getElementById("cursors");
const statusEl = document.getElementById("status");
const clientIdEl = document.getElementById("client-id");
const onlineBadgeEl = document.getElementById("online-badge");
const clearBtn = document.getElementById("clear-btn");

let boardWidth = 64;
let boardHeight = 64;
let activeColor = 7;
let isDrawing = false;
let lastCursorSent = 0;
let socket = null;

const remoteCursors = new Map();

function setStatus(text) {
  statusEl.textContent = "Status: " + text;
}

function setOnlineCount(count) {
  onlineBadgeEl.textContent = count + " online";
}

function drawPixel(x, y, colorIndex) {
  ctx.fillStyle = PALETTE[colorIndex] || PALETTE[0];
  ctx.fillRect(x, y, 1, 1);
}

function renderHexBoard(hex) {
  for (let i = 0; i < hex.length; i += 1) {
    const color = parseInt(hex[i], 16) || 0;
    const x = i % boardWidth;
    const y = Math.floor(i / boardWidth);
    drawPixel(x, y, color);
  }
}

function updateRemoteCursor(id, x, y) {
  let tag = remoteCursors.get(id);
  if (!tag) {
    tag = document.createElement("div");
    tag.className = "cursor-tag";
    tag.textContent = id;
    cursorsEl.appendChild(tag);
    remoteCursors.set(id, tag);
  }
  const rect = canvas.getBoundingClientRect();
  const px = (x / boardWidth) * rect.width;
  const py = (y / boardHeight) * rect.height;
  tag.style.left = px + "px";
  tag.style.top = py + "px";
}

function removeRemoteCursor(id) {
  const tag = remoteCursors.get(id);
  if (tag) {
    tag.remove();
    remoteCursors.delete(id);
  }
}

function buildPalette() {
  PALETTE.forEach((hex, index) => {
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = index === activeColor ? "swatch active" : "swatch";
    btn.style.background = hex;
    btn.title = index === 0 ? "Erase (0)" : "Color " + index;
    btn.addEventListener("click", () => {
      activeColor = index;
      const all = paletteEl.querySelectorAll(".swatch");
      all.forEach((el, idx) => el.classList.toggle("active", idx === index));
    });
    paletteEl.appendChild(btn);
  });
}

function sendJson(payload) {
  if (!socket || socket.readyState !== WebSocket.OPEN) {
    return;
  }
  socket.send(JSON.stringify(payload));
}

function pointerToCell(event) {
  const rect = canvas.getBoundingClientRect();
  const relX = (event.clientX - rect.left) / rect.width;
  const relY = (event.clientY - rect.top) / rect.height;
  const x = Math.floor(relX * boardWidth);
  const y = Math.floor(relY * boardHeight);
  return {
    x: Math.max(0, Math.min(boardWidth - 1, x)),
    y: Math.max(0, Math.min(boardHeight - 1, y)),
  };
}

function paintFromEvent(event) {
  const cell = pointerToCell(event);
  drawPixel(cell.x, cell.y, activeColor);
  sendJson({ type: "paint", x: cell.x, y: cell.y, color: activeColor });
}

function handleMessage(msg) {
  if (msg.type === "init") {
    boardWidth = msg.width;
    boardHeight = msg.height;
    canvas.width = boardWidth;
    canvas.height = boardHeight;
    clientIdEl.textContent = "You: " + msg.id;
    setOnlineCount(msg.online);
    renderHexBoard(msg.pixels);
    return;
  }
  if (msg.type === "paint") {
    drawPixel(msg.x, msg.y, msg.color);
    return;
  }
  if (msg.type === "clear") {
    ctx.fillStyle = PALETTE[0];
    ctx.fillRect(0, 0, boardWidth, boardHeight);
    return;
  }
  if (msg.type === "cursor") {
    updateRemoteCursor(msg.id, msg.x, msg.y);
    return;
  }
  if (msg.type === "presence") {
    setOnlineCount(msg.online);
    return;
  }
  if (msg.type === "leave") {
    removeRemoteCursor(msg.id);
    setOnlineCount(msg.online);
  }
}

function connectSocket() {
  const proto = window.location.protocol === "https:" ? "wss:" : "ws:";
  const wsUrl = proto + "//" + window.location.host + "/ws";
  socket = new WebSocket(wsUrl);

  socket.addEventListener("open", () => {
    setStatus("Connected (" + wsUrl + ")");
  });
  socket.addEventListener("message", (event) => {
    try {
      handleMessage(JSON.parse(event.data));
    } catch (err) {
      setStatus("Bad message: " + err.message);
    }
  });
  socket.addEventListener("close", () => {
    setStatus("Disconnected — refresh to reconnect");
  });
  socket.addEventListener("error", () => {
    setStatus("WebSocket connection error");
  });
}

function bindEvents() {
  canvas.addEventListener("pointerdown", (event) => {
    isDrawing = true;
    canvas.setPointerCapture(event.pointerId);
    paintFromEvent(event);
  });
  canvas.addEventListener("pointermove", (event) => {
    const cell = pointerToCell(event);
    const now = Date.now();
    if (now - lastCursorSent >= CURSOR_THROTTLE_MS) {
      lastCursorSent = now;
      sendJson({ type: "cursor", x: cell.x, y: cell.y });
    }
    if (isDrawing) {
      paintFromEvent(event);
    }
  });
  canvas.addEventListener("pointerup", () => {
    isDrawing = false;
  });
  clearBtn.addEventListener("click", () => {
    sendJson({ type: "clear" });
  });
}

buildPalette();
bindEvents();
connectSocket();
