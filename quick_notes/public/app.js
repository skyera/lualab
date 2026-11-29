const formEl = document.getElementById("note-form");
const inputEl = document.getElementById("note-input");
const colorEl = document.getElementById("color-select");
const gridEl = document.getElementById("notes-grid");
const countEl = document.getElementById("count");
const statusEl = document.getElementById("status");

function setStatus(message) {
  statusEl.textContent = "Status: " + message;
}

function createNoteCard(note) {
  const card = document.createElement("article");
  card.className = "note " + (note.color || "yellow");

  const top = document.createElement("div");
  top.className = "note-top";

  const text = document.createElement("p");
  text.className = "note-text";
  text.textContent = note.text;

  const delBtn = document.createElement("button");
  delBtn.type = "button";
  delBtn.className = "del-btn";
  delBtn.textContent = "x";
  delBtn.title = "Delete note";
  delBtn.addEventListener("click", () => deleteNote(note.id));

  top.appendChild(text);
  top.appendChild(delBtn);

  const time = document.createElement("div");
  time.className = "note-time";
  time.textContent = note.created || "";

  card.appendChild(top);
  card.appendChild(time);
  return card;
}

function renderNotes(notes) {
  gridEl.replaceChildren();
  countEl.textContent = notes.length + " note(s)";
  if (notes.length === 0) {
    const empty = document.createElement("p");
    empty.className = "empty";
    empty.textContent = "No notes yet — add your first one above!";
    gridEl.appendChild(empty);
    return;
  }
  notes.forEach((note) => {
    gridEl.appendChild(createNoteCard(note));
  });
}

async function loadNotes() {
  try {
    const res = await fetch("/api/notes");
    if (!res.ok) {
      throw new Error("HTTP " + res.status);
    }
    const notes = await res.json();
    renderNotes(Array.isArray(notes) ? notes : []);
    setStatus("Ready");
  } catch (err) {
    setStatus("Load failed: " + err.message);
  }
}

async function addNote(event) {
  event.preventDefault();
  const text = inputEl.value.trim();
  if (!text) {
    return;
  }
  try {
    const res = await fetch("/api/notes", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ text, color: colorEl.value }),
    });
    if (!res.ok) {
      throw new Error("HTTP " + res.status);
    }
    inputEl.value = "";
    await loadNotes();
    setStatus("Saved to notes.json");
  } catch (err) {
    setStatus("Save failed: " + err.message);
  }
}

async function deleteNote(id) {
  try {
    const res = await fetch("/api/notes/" + encodeURIComponent(id), {
      method: "DELETE",
    });
    if (!res.ok) {
      throw new Error("HTTP " + res.status);
    }
    await loadNotes();
    setStatus("Deleted note");
  } catch (err) {
    setStatus("Delete failed: " + err.message);
  }
}

formEl.addEventListener("submit", addNote);
loadNotes();
