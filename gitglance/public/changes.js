// Changes page: /changes?repo=PATH[&view=unpushed | &commit=ID]
// File names, contents and commit messages are untrusted; dom.js only sets
// text.

import {
  buildBrowseUrl, buildChangesUrl, byId, createAge, createElement,
  createLink, fetchJson, renderTabs,
} from "/dom.js";

const MARKERS = { added: "+", removed: "-", same: " ", note: "" };

const SHORT_ID_LENGTH = 7;

const params = new URLSearchParams(location.search);
const repo = params.get("repo") ?? "";

function createDiffLine(line) {
  const row = createElement("div", `line diff-${line.kind}`);
  row.append(
    createElement("span", "number", line.number ?? ""),
    createElement("code", "", `${MARKERS[line.kind]} ${line.text}`),
  );
  return row;
}

function createHunk(hunk) {
  const block = createElement("div", "hunk");
  if (hunk.context) {
    block.append(createElement("div", "hunk-context", hunk.context));
  }
  block.append(...hunk.lines.map(createDiffLine));
  return block;
}

function createFileTitle(file) {
  const title = createElement("summary", "file-title");
  const name = file.old_path ? `${file.old_path} → ${file.path}` : file.path;
  title.append(createElement("span", "name", name));
  if (file.state !== "modified") {
    title.append(" ", createElement("span", "age", file.state));
  }
  title.append(
    " ", createElement("span", "good", `+${file.added}`),
    " ", createElement("span", "bad", `-${file.removed}`),
  );
  return title;
}

function createFile(file) {
  const section = createElement("details", "diff-file");
  section.open = true;
  section.append(createFileTitle(file));
  if (file.notice) {
    section.append(createElement("p", "path", file.notice));
  }
  if (file.hunks.length > 0) {
    const source = createElement("div", "source");
    source.append(...file.hunks.map(createHunk));
    section.append(source);
  }
  return section;
}

function createNewFiles({ new_files: names, has_more_new_files: hasMore }) {
  if (names.length === 0) {
    return [];
  }
  const list = createElement("ul", "");
  list.append(...names.map((name) => createElement("li", "", name)));
  const title = "New files, not added to git yet (contents not shown)";
  const parts = [createElement("h2", "", title), list];
  if (hasMore) {
    parts.push(createElement("p", "path", "Only the first ones are listed."));
  }
  return parts;
}

function createCutOffNotice(isCutOff) {
  return isCutOff
    ? [createElement("p", "notice",
      "This diff is over 1 MB, so the rest is not shown.")]
    : [];
}

function renderUncommitted(view) {
  const parts = [
    ...createCutOffNotice(view.is_cut_off),
    ...view.files.map(createFile),
    ...createNewFiles(view),
  ];
  if (parts.length === 0) {
    parts.push(createElement("p", "", "No uncommitted changes."));
  }
  byId("content").replaceChildren(...parts);
  return `${view.files.length} changed, ${view.new_files.length} new`;
}

function createCommitRow(commit) {
  const row = document.createElement("tr");
  const url = buildChangesUrl(repo, { commit: commit.id });
  const idCell = createElement("td", "sync");
  idCell.append(createLink("", commit.id.slice(0, SHORT_ID_LENGTH), url));
  const ageCell = createElement("td", "sync");
  ageCell.append(createAge(commit.time));
  row.append(
    idCell, ageCell,
    createElement("td", "subject", commit.subject || "(no message)"),
    createElement("td", "age", commit.author),
  );
  return row;
}

function renderUnpushed({ commits, upstream, ahead }) {
  if (commits.length === 0) {
    byId("content").replaceChildren(createElement("p", "", upstream
      ? `Everything is on ${upstream}.`
      : "This branch has no upstream to compare with."));
    return "nothing to list";
  }
  const body = document.createElement("tbody");
  body.append(...commits.map(createCommitRow));
  const table = document.createElement("table");
  table.append(body);
  byId("content").replaceChildren(table);
  const shown = ahead > commits.length ? `newest ${commits.length} of ` : "";
  return `${shown}${ahead} not on ${upstream}`;
}

function renderCommit(view) {
  const { detail } = view;
  const title = createElement("h2", "", detail.subject || "(no message)");
  const byline = createElement("p", "path", `${detail.author} · `);
  byline.append(createAge(detail.time), ` · ${detail.id}`);
  byId("content").replaceChildren(
    title, byline,
    ...(detail.body ? [createElement("p", "message", detail.body)] : []),
    ...createCutOffNotice(view.is_cut_off),
    ...view.files.map(createFile),
  );
  return `${detail.id.slice(0, SHORT_ID_LENGTH)} · `
    + `${view.files.length} changed`;
}

/** Choose the API path, tab and renderer for this page's address. */
function selectView() {
  const commitId = params.get("commit");
  if (commitId !== null) {
    const query = new URLSearchParams({ repo, id: commitId });
    return [`/api/commit?${query}`, "", renderCommit];
  }
  const query = new URLSearchParams({ repo });
  return params.get("view") === "unpushed"
    ? [`/api/unpushed?${query}`, "unpushed", renderUnpushed]
    : [`/api/changes?${query}`, "changes", renderUncommitted];
}

async function loadPage() {
  try {
    const [url, tab, renderView] = selectView();
    const view = await fetchJson(url);
    document.title = `Changes in ${view.name} - gitglance`;
    byId("crumbs").append(
      " / ", createLink("", view.name, buildBrowseUrl(repo, "folder", "")));
    renderTabs(tab, repo, view);
    const branch = view.branch ?? "(detached)";
    byId("summary").textContent = `${branch} · ${renderView(view)}`;
  } catch (error) {
    byId("summary").textContent = "";
    byId("error").textContent = `Cannot open this page: ${error.message}`;
    byId("error").hidden = false;
  }
}

loadPage();
