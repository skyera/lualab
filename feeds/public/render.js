// Builds the parts of the page. All text from feeds is set as plain text;
// article content goes through sanitize.js.

import { describeFeed, formatAge, formatDate } from "./format.js";
import { sanitizeHtml } from "./sanitize.js";
import { groupSuggestions } from "./suggestions.js";

const VIEWS = [
  ["unread", "Unread"],
  ["all", "All"],
  ["starred", "Starred"],
  ["suggested", "Suggested"],
];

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

/** Fill the sidebar; `open({ view, feedId })` shows another list. */
export function renderSidebar(overview, state, open) {
  const counts = { unread: overview.unread, starred: overview.starred };
  byId("views").replaceChildren(...VIEWS.map(([view, label]) => {
    const isCurrent = state.feedId === null && state.view === view;
    return createNavigationButton(label, counts[view], isCurrent,
      () => open({ view, feedId: null }));
  }));
  byId("feeds").replaceChildren(...overview.feeds.map((feed) => {
    const button = createNavigationButton(feed.title, feed.unread,
      state.feedId === feed.id, () => open({ view: "all", feedId: feed.id }));
    button.title = `${feed.url}\n${describeFeed(feed, getNow())}`;
    button.classList.toggle("failed", Boolean(feed.error));
    return button;
  }));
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
  byId("article-content").replaceChildren(
    sanitizeHtml(article.html, article.link ?? article.feed_url));
  byId("reader").scrollTop = 0;
}

export function clearArticle() {
  byId("reader-empty").hidden = false;
  byId("article").hidden = true;
  byId("article-content").replaceChildren();
}
