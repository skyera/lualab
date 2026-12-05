// DOM rendering for the "System" summary card and the collapsible
// "Hardware details" section (hwinfo_tui tabs from /api/facts).
import { mergeSummaryRows } from "./summary.js";

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) {
    node.className = className;
  }
  if (text !== undefined) {
    node.textContent = text;
  }
  return node;
}

/** Render the merged summary rows into the #summary list. */
export function renderSummary(staticRows, snapshot) {
  const rows = mergeSummaryRows(staticRows, snapshot).map((row) => {
    const line = element("div", "fact-row");
    line.append(
      element("span", "fact-label", row.label),
      element("span", row.live ? "fact-value live" : "fact-value",
        row.value),
    );
    return line;
  });
  document.getElementById("summary").replaceChildren(...rows);
}

function buildGroup(group) {
  const section = element("div", "hw-group");
  section.append(element("h3", "", group.title));
  const table = element("table");
  (group.items || []).forEach((item) => {
    const row = element("tr");
    row.append(element("th", "", item.label),
      element("td", "", String(item.value)));
    table.append(row);
  });
  section.append(table);
  return section;
}

function openTabTitles(container) {
  const open = new Set();
  container.querySelectorAll("details.hw-tab[open]").forEach((node) => {
    open.add(node.dataset.title);
  });
  return open;
}

function buildTab(tab, isOpen) {
  const details = element("details", "hw-tab");
  details.dataset.title = tab.title;
  details.open = isOpen;
  details.append(element("summary", "", tab.title));
  (tab.groups || []).forEach((group) => details.append(buildGroup(group)));
  return details;
}

/**
 * Render hwinfo tabs into #details-body, keeping open tabs open across
 * refreshes. `detailsError` explains why there are no tabs.
 */
export function renderDetails(tabs, detailsError) {
  const container = document.getElementById("details-body");
  const open = openTabTitles(container);
  const nodes = tabs.map((tab) => buildTab(tab, open.has(tab.title)));
  if (detailsError) {
    nodes.unshift(element("div", "sub", detailsError));
  }
  container.replaceChildren(...nodes);
}
