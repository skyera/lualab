const clockEl = document.getElementById("clock");
const barEl = document.getElementById("bar");
const statusEl = document.getElementById("status");
const startBtn = document.getElementById("start-btn");
const pauseBtn = document.getElementById("pause-btn");
const resetBtn = document.getElementById("reset-btn");

function formatTime(seconds) {
  const mins = String(Math.floor(seconds / 60)).padStart(2, "0");
  const secs = String(seconds % 60).padStart(2, "0");
  return mins + ":" + secs;
}

function render(state) {
  const pct = state.total > 0 ? (state.remaining / state.total) * 100: 0;
  clockEl.textContent = formatTime(state.remaining);
  barEl.style.width = pct.toFixed(1) + "%";
  const label = state.running ? "Running" : "Paused";
  statusEl.textContent = label + " | " + state.tabs + " tab(s) connected";
}

async function sendAction(endpoint) {
  try {
    const res = await fetch(endpoint, { method: "POST" });
    if (!res.ok) {
      throw new Error("HTTP " + res.status);
    }
    render(await res.json());
  } catch(err) {
    statusEl.textContent = "Action failed: " + err.message;
  }
};

  startBtn.addEventListener("click", () => sendAction("/api/start"));
  pauseBtn.addEventListener("click", () => sendAction("/api/pause"));
  resetBtn.addEventListener("click", () => sendAction("/api/reset"));

  const stream = new EventSource("/events");
  stream.onmessage = (event) => {
    render(JSON.parse(event.data));
  };
  stream.onerror = () => {
    statusEl.textContent = "Disconnected - retrying...";
  };
