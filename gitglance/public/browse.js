// Source browser page: /browse?repo=PATH[&folder=PATH | &file=PATH][#L10]
// All names and file contents are untrusted; dom.js only sets text.

import {
  buildBrowseUrl, byId, createElement, createLink,
} from "/dom.js";

const SHORT_COMMIT_LENGTH = 8;
const KIND_LABELS = { link: "symlink", submodule: "submodule" };

const params = new URLSearchParams(location.search);
const repo = params.get("repo") ?? "";
const isFile = params.has("file");
const path = params.get(isFile ? "file" : "folder") ?? "";

function formatSize(bytes) {
  if (bytes < 1024) {
    return `${bytes} B`;
  }
  const kilobytes = bytes / 1024;
  return kilobytes < 1024
    ? `${kilobytes.toFixed(1)} KB`
    : `${(kilobytes / 1024).toFixed(1)} MB`;
}

function renderCrumbs(name) {
  const crumbs = [createLink("", name, buildBrowseUrl(repo, "folder", ""))];
  const segments = path === "" ? [] : path.split("/");
  segments.forEach((segment, index) => {
    const isLast = index === segments.length - 1;
    const target = segments.slice(0, index + 1).join("/");
    crumbs.push(isLast
      ? createElement("strong", "", segment)
      : createLink("", segment, buildBrowseUrl(repo, "folder", target)));
  });
  byId("crumbs").append(...crumbs.flatMap((crumb) => [" / ", crumb]));
}

function createEntryRow(entry) {
  const target = path === "" ? entry.name : `${path}/${entry.name}`;
  const isFolder = entry.kind === "folder";
  const row = document.createElement("tr");
  const nameCell = document.createElement("td");
  nameCell.append(createLink(
    isFolder ? "name" : "",
    isFolder ? `${entry.name}/` : entry.name,
    buildBrowseUrl(repo, isFolder ? "folder" : "file", target),
  ));
  const detail = KIND_LABELS[entry.kind]
    ?? (isFolder ? "" : formatSize(entry.size));
  row.append(nameCell, createElement("td", "size", detail));
  return row;
}

function renderFolder({ entries }) {
  const body = document.createElement("tbody");
  body.append(...entries.map(createEntryRow));
  const table = document.createElement("table");
  table.append(body);
  byId("content").replaceChildren(table);
  return `${entries.length} items`;
}

function createLine(line, index) {
  const row = createElement("div", "line");
  row.id = `L${index + 1}`;
  const code = createElement("code", "");
  const spans = typeof line === "string" ? [["plain", line]] : line;
  code.append(...spans.map(([kind, text]) =>
    createElement("span", `code-${kind}`, text)));
  row.append(createLink("number", String(index + 1), `#${row.id}`), code);
  return row;
}

function renderFile({ lines, notice, size }) {
  const sizeText = size === undefined ? "" : formatSize(size);
  if (!lines) {
    byId("content").replaceChildren(createElement("p", "", notice));
    return sizeText;
  }
  const source = createElement("div", "source");
  source.append(...lines.map(createLine));
  byId("content").replaceChildren(source);
  return `${lines.length} lines · ${sizeText}`;
}

function showTargetLine() {
  document.querySelector(".line.target")?.classList.remove("target");
  const line = /^#L\d+$/.test(location.hash) && byId(location.hash.slice(1));
  if (line) {
    line.classList.add("target");
    line.scrollIntoView({ block: "center" });
  }
}

async function fetchView() {
  const query = new URLSearchParams({ repo, path });
  const response = await fetch(`/api/${isFile ? "file" : "tree"}?${query}`);
  if (!response.ok) {
    throw new Error((await response.text()).trim());
  }
  return response.json();
}

async function loadPage() {
  try {
    const view = await fetchView();
    document.title = `${path || view.name} - gitglance`;
    renderCrumbs(view.name);
    const summary = isFile ? renderFile(view) : renderFolder(view);
    const branch = view.branch ?? "(detached)";
    const commit = view.commit.slice(0, SHORT_COMMIT_LENGTH);
    byId("summary").textContent = `${branch} @ ${commit} · ${summary}`;
    byId("note").textContent =
      "This repo has uncommitted changes, which are not shown here.";
    byId("note").hidden = !view.dirty;
    showTargetLine();
  } catch (error) {
    byId("summary").textContent = "";
    byId("error").textContent = `Cannot open this page: ${error.message}`;
    byId("error").hidden = false;
  }
}

window.addEventListener("hashchange", showTargetLine);
loadPage();
