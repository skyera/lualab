// The tools below the list of feeds.

import { describeMuted } from "./format.js";
import { byId } from "./render.js";
import { post, request } from "./requests.js";

function showMutedError(error) {
  byId("muted-error").hidden = !error;
  byId("muted-error").textContent = error?.message ?? "";
}

async function openMutedWords(mutedCount) {
  const { words } = await request("/api/muted-words");
  byId("muted-words").value = words.join("\n");
  byId("muted-status").textContent = describeMuted(mutedCount);
  showMutedError(null);
  byId("muted-dialog").showModal();
}

/** Save and close; after a failure the dialog stays open with the text. */
async function saveMutedWords(event, reload) {
  event.preventDefault();
  byId("muted-save").disabled = true;
  try {
    await post("/api/muted-words", { text: byId("muted-words").value });
    byId("muted-dialog").close();
    await reload();
  } catch (error) {
    showMutedError(error);
  } finally {
    byId("muted-save").disabled = false;
  }
}

/**
 * Connect the tools. `page` has attempt(action), which shows a failure,
 * getOverview(), and reload(), which updates the lists.
 */
export function connectTools(page) {
  byId("open-muted").addEventListener("click", () => page.attempt(
    () => openMutedWords(page.getOverview().muted)));
  byId("muted-cancel").addEventListener("click",
    () => byId("muted-dialog").close());
  byId("muted-form").addEventListener("submit",
    (event) => saveMutedWords(event, page.reload));
}
