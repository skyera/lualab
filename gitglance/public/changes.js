// Changes page: /changes?repo=PATH
// File names and contents are untrusted; dom.js only sets text.

import {
  buildBrowseUrl, byId, createElement, createLink, fetchJson, renderTabs,
} from "/dom.js";

const MARKERS = { added: "+", removed: "-", same: " ", note: "" };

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

async function loadPage() {
  try {
    const query = new URLSearchParams({ repo });
    const view = await fetchJson(`/api/changes?${query}`);
    document.title = `Changes in ${view.name} - gitglance`;
    byId("crumbs").append(
      " / ", createLink("", view.name, buildBrowseUrl(repo, "folder", "")));
    renderTabs("changes", repo, view);
    const branch = view.branch ?? "(detached)";
    byId("summary").textContent = `${branch} · ${renderUncommitted(view)}`;
  } catch (error) {
    byId("summary").textContent = "";
    byId("error").textContent = `Cannot open this page: ${error.message}`;
    byId("error").hidden = false;
  }
}

loadPage();
