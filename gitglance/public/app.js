// gitglance page: polls /api/repos and renders the table.
// Repo names, branches and subjects are untrusted; only textContent is used.

import {
  buildBrowseUrl, buildChangesUrl, byId, createAge, createElement,
  createLink, fetchJson,
} from "/dom.js";

const REFRESH_MS = 10000;
const CHANGE_KINDS = [
  ["conflicts", "conflict", "bad"],
  ["staged", "staged", "attention"],
  ["modified", "modified", "attention"],
  ["untracked", "untracked", "attention"],
];
const FILTERS = {
  all: () => true,
  attention: (repo) => repo.attention,
  dirty: (repo) => Boolean(repo.dirty),
  unpushed: (repo) => (repo.status?.ahead ?? 0) > 0,
};

const state = { result: null, filter: "all", search: "" };
let activeRequest = null;
let refreshTimer = null;

function createCell(className, ...children) {
  const cell = createElement("td", className);
  cell.append(...children);
  return cell;
}

function describeBranch(status) {
  if (status.detached) {
    return "(detached)";
  }
  return status.unborn ? `${status.branch} (no commits)` : status.branch;
}

function canOpen(repo) {
  return state.result.can_browse && Boolean(repo.status?.oid);
}

/** Create a line of text that links to `url` when the repo can be opened. */
function createRepoLine(repo, className, text, url) {
  const line = createElement("div", className);
  line.append(canOpen(repo) ? createLink("", text, url) : text);
  return line;
}

function createChanges(repo) {
  const url = buildChangesUrl(repo.path);
  const parts = CHANGE_KINDS
    .filter(([key]) => repo.status[key] > 0)
    .map(([key, label, className]) =>
      createRepoLine(repo, className, `${repo.status[key]} ${label}`, url));
  if (parts.length === 0) {
    parts.push(createElement("div", "good", "clean"));
  }
  if (repo.status.stashes > 0) {
    parts.push(createElement("div", "age", `${repo.status.stashes} stashed`));
  }
  return parts;
}

function createSync(repo) {
  const { status } = repo;
  if (status.upstream_gone) {
    return createElement("span", "age", "upstream deleted");
  }
  if (status.ahead === undefined) {
    return createElement("span", "age", "no upstream");
  }
  const parts = [];
  if (status.ahead > 0) {
    const url = buildChangesUrl(repo.path, { view: "unpushed" });
    const label = `↑${status.ahead}`;
    parts.push(canOpen(repo) ? createLink("", label, url) : label);
  }
  if (status.behind > 0) {
    parts.push(` ↓${status.behind}`);
  }
  if (parts.length === 0) {
    return createElement("span", "good", "✓ in sync");
  }
  const sync = createElement("span", "attention");
  sync.append(...parts);
  return sync;
}

function createCommit(commit) {
  if (!commit) {
    return [];
  }
  return [
    createAge(commit.time), " ",
    createElement("span", "subject", commit.subject),
  ];
}

function createRow(repo) {
  const row = document.createElement("tr");
  row.append(createCell(
    "",
    createRepoLine(
      repo, "name", repo.name, buildBrowseUrl(repo.path, "folder", "")),
    createElement("div", "path", repo.path),
  ));
  if (repo.error) {
    const cell = createCell("bad", repo.error);
    cell.colSpan = 4;
    row.append(cell);
    return row;
  }
  row.append(
    createCell("branch", describeBranch(repo.status)),
    createCell("", ...createChanges(repo)),
    createCell("sync", createSync(repo)),
    createCell("", ...createCommit(repo.commit)),
  );
  return row;
}

function isVisible(repo) {
  const text = `${repo.name} ${repo.status?.branch ?? ""}`.toLowerCase();
  return FILTERS[state.filter](repo) && text.includes(state.search);
}

function showNotice(id, text) {
  byId(id).textContent = text;
  byId(id).hidden = text === "";
}

function render() {
  if (!state.result) {
    return;
  }
  const { repos, warnings, roots } = state.result;
  const visible = repos.filter(isVisible);
  const attention = repos.filter(FILTERS.attention).length;
  const time = new Date(state.result.scanned_at * 1000).toLocaleTimeString();
  byId("summary").textContent =
    `${repos.length} repos · ${attention} need attention · ${time}`;
  byId("repos").replaceChildren(...visible.map(createRow));
  byId("log-out").hidden = !state.result.can_log_out;
  showNotice("warnings", warnings.join("\n"));
  byId("empty").hidden = visible.length > 0;
  byId("empty").textContent = repos.length > 0
    ? "No repos match this filter."
    : `No git repositories found in ${roots.join(", ")}.`;
}

async function refresh() {
  clearTimeout(refreshTimer);
  activeRequest?.abort();
  const request = new AbortController();
  activeRequest = request;
  try {
    state.result = await fetchJson("/api/repos", request.signal);
    showNotice("error", "");
    render();
  } catch (error) {
    if (request.signal.aborted) {
      return;
    }
    showNotice("error", `Refresh failed: ${error.message}. `
      + "Any rows below are from the last successful scan.");
  }
  if (!document.hidden) {
    refreshTimer = setTimeout(refresh, REFRESH_MS);
  }
}

function selectFilter(event) {
  const button = event.target.closest("button");
  if (!button) {
    return;
  }
  state.filter = button.dataset.filter;
  for (const other of byId("filters").querySelectorAll("button")) {
    other.setAttribute("aria-pressed", String(other === button));
  }
  render();
}

byId("refresh").addEventListener("click", refresh);
byId("filters").addEventListener("click", selectFilter);
byId("search").addEventListener("input", (event) => {
  state.search = event.target.value.trim().toLowerCase();
  render();
});
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) {
    refresh();
  }
});
refresh();
