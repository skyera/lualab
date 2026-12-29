// Builds the parts of the page. All text from feeds is set as plain text;
// article content goes through sanitize.js.

import {
  describeFeed, formatAge, formatDate, groupByFolder,
} from "./format.js";
import { sanitizeHtml } from "./sanitize.js";
import { groupSuggestions } from "./suggestions.js";

const VIEWS = [
  ["unread", "Unread"],
  ["all", "All"],
  ["starred", "Starred"],
  ["suggested", "Suggested"],
];

const CLOSED_FOLDERS_KEY = "feeds.closedFolders";

export const byId = (id) => document.getElementById(id);

const getNow = () => Date.now() / 1000;

function createElement(tag, className, text) {
  const element = document.createElement(tag);
  element.className = className;
  element.textContent = text ?? "";
  return element;
}

function createNavigationButton(label, count, isCurrent, onClick) {
  const button = createElement("button", "nav-item");
  button.type = "button";
  button.append(createElement("span", "nav-label", label));
  if (count > 0) {
    button.append(createElement("span", "count", String(count)));
  }
  if (isCurrent) {
    button.setAttribute("aria-current", "true");
  }
  button.addEventListener("click", onClick);
  return button;
}

function createFeedButton(feed, state, open) {
  const button = createNavigationButton(feed.title, feed.unread,
    state.feedId === feed.id, () => open({ view: "all", feedId: feed.id }));
  button.title = `${feed.url}\n${describeFeed(feed, getNow())}`;
  button.classList.toggle("failed", Boolean(feed.error));
  return button;
}

function readClosedFolders() {
  try {
    return new Set(JSON.parse(localStorage.getItem(CLOSED_FOLDERS_KEY)));
  } catch {
    return new Set(); // damaged or blocked; all folders are then open
  }
}

function saveFolderState(name, isOpen) {
  const closed = readClosedFolders();
  closed[isOpen ? "delete" : "add"](name);
  try {
    localStorage.setItem(CLOSED_FOLDERS_KEY, JSON.stringify([...closed]));
  } catch (error) {
    console.warn("Cannot remember closed folders:", error);
  }
}

function createFolder(folder, isOpen, state, open) {
  const list = createElement("div", "folder-feeds");
  list.append(...folder.feeds.map(
    (feed) => createFeedButton(feed, state, open)));
  const toggle = createElement("button", "folder-toggle");
  toggle.type = "button";
  toggle.setAttribute("aria-label", `Show the feeds in ${folder.name}`);
  const show = (isShown) => {
    list.hidden = !isShown;
    toggle.textContent = isShown ? "▾" : "▸";
    toggle.setAttribute("aria-expanded", String(isShown));
  };
  show(isOpen);
  toggle.addEventListener("click", () => {
    show(list.hidden);
    saveFolderState(folder.name, !list.hidden);
  });
  const heading = createElement("div", "folder-heading");
  heading.append(toggle, createNavigationButton(folder.name, folder.unread,
    state.folder === folder.name,
    () => open({ view: "all", folder: folder.name })));
  const element = createElement("div", "folder");
  element.append(heading, list);
  return element;
}

function renderFeedList(feeds, state, open) {
  const { folders, loose } = groupByFolder(feeds);
  const closed = readClosedFolders();
  byId("feeds").replaceChildren(
    ...folders.map((folder) =>
      createFolder(folder, !closed.has(folder.name), state, open)),
    ...loose.map((feed) => createFeedButton(feed, state, open)),
  );
  byId("folder-names").replaceChildren(
    ...folders.map((folder) => new Option(folder.name)));
}

/** Fill the sidebar; `open({ view, feedId, folder })` shows another list. */
export function renderSidebar(overview, state, open) {
  const counts = { unread: overview.unread, starred: overview.starred };
  byId("views").replaceChildren(...VIEWS.map(([view, label]) => {
    const isCurrent = state.view === view
      && state.feedId === null && state.folder === null;
    return createNavigationButton(label, counts[view], isCurrent,
      () => open({ view }));
  }));
  renderFeedList(overview.feeds, state, open);
  document.title = overview.unread > 0 ? `(${overview.unread}) Feeds`
    : "Feeds";
}

/** Show the state of the open feed above its articles. */
export function renderFeedBar(feed) {
  byId("feed-bar").hidden = !feed;
  if (feed) {
    byId("feed-status").textContent = describeFeed(feed, getNow());
    byId("feed-status").classList.toggle("failed", Boolean(feed.error));
  }
}

function createSuggestion(site, isAdding, onAdd) {
  const row = createElement("div", "suggestion");
  const text = createElement("div", "suggestion-text");
  text.append(
    createElement("div", "suggestion-name", site.name),
    createElement("div", "details", site.description),
  );
  row.append(text);
  if (site.isFollowed) {
    row.append(createElement("span", "details", "✓ Following"));
    return row;
  }
  const button = createElement("button", "", isAdding ? "Adding..." : "Add");
  button.type = "button";
  button.disabled = isAdding;
  button.setAttribute("aria-label", `Add ${site.name}`);
  button.addEventListener("click", () => onAdd(site));
  row.append(button);
  return row;
}

/** Fill the Suggested page; `addingUrls` are the sites being added now. */
export function renderSuggestions(feeds, addingUrls, onAdd) {
  const groups = groupSuggestions(feeds).map(({ topic, sites }) => {
    const group = createElement("section", "suggestion-group");
    group.append(createElement("h2", "", topic), ...sites.map(
      (site) => createSuggestion(site, addingUrls.has(site.url), onAdd)));
    return group;
  });
  byId("suggestions").replaceChildren(...groups);
}

/** Show either the Suggested page or a list of articles. */
export function showSuggestions(isShown) {
  byId("suggestions").hidden = !isShown;
  byId("list-tools").hidden = isShown;
  byId("articles").hidden = isShown;
}

function createArticleRow(article, onOpen) {
  const row = createElement("button", "article-row");
  row.type = "button";
  row.dataset.id = article.id;
  const details = createElement("span", "details",
    `${article.feed_title} · ${formatAge(article.published, getNow())}`);
  row.append(
    createElement("span", "title", article.title),
    details,
    createElement("span", "snippet", article.snippet),
  );
  row.addEventListener("click", () => onOpen(article));
  updateArticleRow(row, article);
  return row;
}

export function updateArticleRow(row, article) {
  row.classList.toggle("unread", article.is_read === 0);
  row.classList.toggle("starred", article.is_starred === 1);
}

export function appendArticles(articles, onOpen) {
  byId("articles").append(...articles.map(
    (article) => createArticleRow(article, onOpen)));
}

export function findArticleRow(id) {
  return byId("articles").querySelector(`[data-id="${id}"]`);
}

export function renderStar(isStarred) {
  byId("star").textContent = isStarred ? "★ Starred" : "☆ Star";
  byId("star").setAttribute("aria-pressed", String(isStarred));
}

export function renderArticle(article) {
  byId("reader-empty").hidden = true;
  byId("article").hidden = false;
  byId("article-title").textContent = article.title;
  byId("article-source").textContent = [
    article.feed_title, article.author, formatDate(article.published),
  ].filter(Boolean).join(" · ");
  byId("original").hidden = !article.link;
  if (article.link) {
    byId("original").href = article.link;
  }
  renderStar(article.is_starred === 1);
  renderContent(article, Boolean(article.full_html));
}

/** Show the text of an article: what the feed has, or the full version. */
export function renderContent(article, isFull) {
  const html = isFull ? article.full_html : article.html;
  byId("article-content").replaceChildren(
    sanitizeHtml(html, article.link ?? article.feed_url));
  resetSaveButton();
  byId("full").hidden = !article.link;
  byId("full").disabled = false;
  byId("full").textContent = isFull ? "Show feed version" : "Full article";
  byId("reader").scrollTop = 0;
}

export function resetSaveButton() {
  byId("save-wiki").disabled = false;
  byId("save-wiki").textContent = "Save to wiki";
  byId("save-wiki").title = "Create a page in Leaf Wiki";
}

export function renderSaveButton(label) {
  byId("save-wiki").disabled = true;
  byId("save-wiki").textContent = label;
}

export function renderFullArticleLoading() {
  byId("full").disabled = true;
  byId("full").textContent = "Loading...";
}

/** Show the result of an action above the list, or hide it. */
export function showMessage(text) {
  byId("message").hidden = !text;
  byId("message").textContent = text ?? "";
}

export function clearArticle() {
  byId("reader-empty").hidden = false;
  byId("article").hidden = true;
  byId("article-content").replaceChildren();
}
