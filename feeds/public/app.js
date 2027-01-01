// Page logic: what is shown, and what happens on clicks and key presses.

import { describeEmptyList } from "./format.js";
import { loadFullArticle } from "./fulltext.js";
import { findKeyAction } from "./keys.js";
import { buildWikiPage } from "./markdown.js";
import {
  appendArticles, byId, clearArticle, findArticleRow, renderArticle,
  renderContent, renderFeedBar, renderFullArticleLoading, renderSaveButton,
  renderSidebar, renderStar, renderSuggestions, resetSaveButton, showMessage,
  showSuggestions, updateArticleRow,
} from "./render.js";
import { post, request } from "./requests.js";
import { SUGGESTIONS } from "./suggestions.js";
import { connectTools } from "./tools.js";

const IDLE_POLL_MS = 60000;
const BUSY_POLL_MS = 1000;
const SEARCH_DELAY_MS = 250;
const SUGGESTED = "suggested"; // the view that lists sites, not articles

const state = {
  view: "unread",
  feedId: null,
  folder: null, // the open folder; at most one of feedId and folder is set
  search: "",
  articles: [],
  current: null, // the open article, one of `articles`
  content: null, // the same article with its text
  isFullShown: false,
  shownLatestId: 0, // newest article that existed when the list was loaded
  overview: {
    feeds: [], unread: 0, starred: 0, muted: 0, latest_id: 0,
  },
};
let listRequest = null;
let articleRequest = null;
let pollTimer = null;
let searchTimer = null;
const addingUrls = new Set(); // suggested sites that are being added

// ---------------------------------------------------------------------------
// Failures
// ---------------------------------------------------------------------------

function showError(error) {
  showMessage(null); // it was about an earlier action
  byId("error").hidden = !error;
  byId("error").textContent = error?.message ?? "";
}

/** Show a failure next to the open article. */
function showArticleError(error) {
  byId("article-error").hidden = !error;
  byId("article-error").textContent = error?.message ?? "";
}

/** Run an action and show its failure; superseded requests are not one. */
async function attempt(action) {
  try {
    await action();
  } catch (error) {
    if (error.name !== "AbortError") {
      showError(error);
    }
  }
}

// ---------------------------------------------------------------------------
// Lists
// ---------------------------------------------------------------------------

const getOpenFeed = () =>
  state.overview.feeds.find((feed) => feed.id === state.feedId);

function renderOverview() {
  const { overview } = state;
  renderSidebar(overview, state, openView);
  renderFeedBar(getOpenFeed());
  byId("refresh").disabled = overview.busy_count > 0;
  byId("refresh").textContent =
    overview.busy_count > 0 ? "Refreshing..." : "Refresh";
  byId("show-new").hidden = state.view === SUGGESTED
    || overview.latest_id <= state.shownLatestId;
}

async function loadOverview() {
  state.overview = await request("/api/feeds");
  renderOverview();
}

/** Update the sidebar now and then, and often during a refresh. */
async function poll() {
  clearTimeout(pollTimer);
  await attempt(loadOverview);
  const isBusy = state.overview.busy_count > 0;
  pollTimer = setTimeout(poll, isBusy ? BUSY_POLL_MS : IDLE_POLL_MS);
}

function buildListUrl(isNextPage) {
  const query = new URLSearchParams({ view: state.view });
  if (state.feedId !== null) {
    query.set("feed", state.feedId);
  }
  if (state.folder !== null) {
    query.set("folder", state.folder);
  }
  if (state.search !== "") {
    query.set("search", state.search);
  }
  if (isNextPage) {
    const last = state.articles.at(-1);
    query.set("before", `${last.published}:${last.id}`);
  }
  return `/api/articles?${query}`;
}

async function loadArticles(isNextPage) {
  listRequest?.abort();
  listRequest = new AbortController();
  const { articles, has_more: hasMore } = await request(
    buildListUrl(isNextPage), { signal: listRequest.signal });
  if (!isNextPage) {
    state.articles = [];
    byId("articles").replaceChildren();
    byId("list-pane").scrollTop = 0;
  }
  state.articles.push(...articles);
  appendArticles(articles, openArticle);
  byId("more").hidden = !hasMore;
  byId("empty").hidden = state.articles.length > 0;
  byId("empty").textContent =
    describeEmptyList(state, state.overview.feeds.length);
}

/** Load the list from the start, with everything the server has now. */
function reloadList() {
  return attempt(async () => {
    showError(null);
    await loadOverview();
    if (state.view === SUGGESTED) {
      return; // opened while the overview was loading
    }
    const latestId = state.overview.latest_id;
    await loadArticles(false);
    state.shownLatestId = latestId;
    renderOverview();
  });
}

function closeArticle() {
  articleRequest?.abort();
  state.current = null;
  state.content = null;
  document.body.classList.remove("reading");
  clearArticle();
}

function openList({ view, feedId = null, folder = null }) {
  state.view = view;
  state.feedId = feedId;
  state.folder = folder;
  closeArticle();
  showSuggestions(false);
  return reloadList();
}

function openSuggestions() {
  clearTimeout(searchTimer);
  listRequest?.abort();
  state.view = SUGGESTED;
  state.feedId = null;
  state.folder = null;
  state.articles = [];
  closeArticle();
  showError(null);
  byId("more").hidden = true;
  byId("empty").hidden = true;
  showSuggestions(true);
  renderSuggestions(state.overview.feeds, addingUrls, addSuggestion);
  renderOverview();
}

function openView(target) {
  if (target.view === SUGGESTED) {
    openSuggestions();
  } else {
    openList(target);
  }
}

/** Show the open view again after its feeds or articles have changed. */
async function reloadView() {
  if (state.view === SUGGESTED) {
    await attempt(loadOverview);
    openSuggestions();
  } else {
    await reloadList();
  }
}

/** Open the unread articles, or suggestions when there are no feeds yet. */
async function openStart() {
  await attempt(loadOverview);
  if (state.overview.feeds.length === 0 && byId("error").hidden) {
    openSuggestions();
  } else {
    await openList({ view: "unread" });
  }
}

// ---------------------------------------------------------------------------
// Articles
// ---------------------------------------------------------------------------

async function markArticle(article, marks) {
  await post("/api/article", { id: article.id, ...marks });
  for (const [name, value] of Object.entries(marks)) {
    article[name] = Number(value);
  }
  const row = findArticleRow(article.id);
  if (row) {
    updateArticleRow(row, article);
  }
  await loadOverview();
}

function openArticle(article) {
  return attempt(async () => {
    articleRequest?.abort();
    articleRequest = new AbortController();
    const content = await request(`/api/article?id=${article.id}`,
      { signal: articleRequest.signal });
    if (state.current) {
      findArticleRow(state.current.id)?.removeAttribute("aria-current");
    }
    state.current = article;
    const row = findArticleRow(article.id);
    row?.setAttribute("aria-current", "true");
    row?.scrollIntoView({ block: "nearest" });
    state.content = content;
    state.isFullShown = Boolean(content.full_html);
    showArticleError(null);
    renderArticle(content);
    byId("keep-unread").disabled = false;
    document.body.classList.add("reading");
    if (article.is_read === 0) {
      await markArticle(article, { is_read: true });
    }
  });
}

function showContent(isFull) {
  state.isFullShown = isFull;
  renderContent(state.content, isFull);
}

/**
 * Load the full article and keep it, also when another article is opened
 * in the meantime; it is then shown the next time.
 */
async function openFullArticle(content) {
  const isOpen = () => state.content === content;
  renderFullArticleLoading();
  try {
    content.full_html = await loadFullArticle(content.id);
    if (isOpen()) {
      showContent(true);
    }
    await post("/api/article/full",
      { id: content.id, html: content.full_html });
  } catch (error) {
    if (!isOpen()) {
      showError(error);
      return;
    }
    showContent(Boolean(content.full_html));
    showArticleError(error);
  }
}

function toggleFullArticle() {
  if (!state.current || byId("full").hidden || byId("full").disabled) {
    return;
  }
  showArticleError(null);
  if (state.content.full_html) {
    showContent(!state.isFullShown);
  } else {
    openFullArticle(state.content);
  }
}

/** Create a page in Leaf Wiki from the version that is shown. */
async function saveToWiki() {
  const { content } = state;
  const isOpen = () => state.content === content;
  showArticleError(null);
  const page = buildWikiPage(content, byId("article-content"));
  renderSaveButton("Saving...");
  try {
    await post("/api/article/wiki", { page: page.id, content: page.content });
    if (isOpen()) {
      renderSaveButton("Saved ✓");
      byId("save-wiki").title = page.id;
    }
  } catch (error) {
    if (!isOpen()) {
      showError(error);
      return;
    }
    resetSaveButton();
    showArticleError(error);
  }
}

function toggleStar() {
  const article = state.current;
  if (!article) {
    return;
  }
  attempt(async () => {
    await markArticle(article, { is_starred: article.is_starred === 0 });
    if (state.current === article) {
      renderStar(article.is_starred === 1);
    }
  });
}

function keepUnread() {
  byId("keep-unread").disabled = true;
  attempt(() => markArticle(state.current, { is_read: false }));
}

function moveBy(step) {
  const index = state.articles.indexOf(state.current);
  const next = state.articles[index + step];
  if (next) {
    openArticle(next);
  }
}

// ---------------------------------------------------------------------------
// Feeds
// ---------------------------------------------------------------------------

async function addFeed(event) {
  event.preventDefault();
  const button = byId("add-button");
  button.disabled = true;
  button.textContent = "Adding...";
  await attempt(async () => {
    showError(null);
    const { id } = await post("/api/feeds", { url: byId("add-url").value });
    byId("add-url").value = "";
    clearSearch();
    await openList({ view: "all", feedId: id });
  });
  button.disabled = false;
  button.textContent = "Add";
}

/** Follow the suggested sites that are new, then show the start page. */
async function start() {
  let failure = null;
  try {
    await post("/api/suggestions", {
      sites: SUGGESTIONS.map(({ name, url }) => ({ name, url })),
    });
  } catch (error) {
    failure = error;
  }
  await openStart();
  if (failure) { // shown last, because opening a list hides older errors
    showError(new Error(
      `Cannot follow the suggested sites: ${failure.message}`));
  }
}

/** Follow a suggested site and stay on the page to add more. */
async function addSuggestion(site) {
  const render = () =>
    renderSuggestions(state.overview.feeds, addingUrls, addSuggestion);
  addingUrls.add(site.url);
  render();
  await attempt(async () => {
    showError(null);
    await post("/api/feeds", { url: site.url });
    await loadOverview();
  });
  addingUrls.delete(site.url);
  render();
}

function clearSearch() {
  byId("search").value = "";
  state.search = "";
}

function refreshFeeds() {
  if (byId("refresh").disabled) {
    return; // the key works while the button does not
  }
  attempt(async () => {
    showError(null);
    await post("/api/refresh", {});
    await poll();
  });
}

function markAllRead() {
  attempt(async () => {
    if (state.shownLatestId > 0) {
      await post("/api/mark-all-read", {
        last_id: state.shownLatestId,
        feed_id: state.feedId ?? undefined,
        folder: state.folder ?? undefined,
      });
    }
    await reloadList();
  });
}

function openFolderDialog() {
  byId("folder-name").value = getOpenFeed().folder ?? "";
  byId("folder-dialog").returnValue = "";
  byId("folder-dialog").showModal();
}

function moveToFolder() {
  if (byId("folder-dialog").returnValue !== "move") {
    return;
  }
  attempt(async () => {
    showError(null);
    await post("/api/feeds/folder",
      { id: state.feedId, folder: byId("folder-name").value });
    await loadOverview();
  });
}

function askToUnsubscribe() {
  const feed = getOpenFeed();
  byId("confirm-text").textContent = `Unsubscribe from "${feed.title}"? `
    + "This deletes its articles, including starred ones.";
  byId("confirm").returnValue = "";
  byId("confirm").showModal();
}

function unsubscribe() {
  if (byId("confirm").returnValue !== "unsubscribe") {
    return;
  }
  attempt(async () => {
    await post("/api/feeds/delete", { id: state.feedId });
    await openStart();
  });
}

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

function openOriginal() {
  const link = byId("original");
  if (state.current && !link.hidden) {
    link.click();
  }
}

const ACTIONS = {
  openNext: () => moveBy(1),
  openPrevious: () => moveBy(-1),
  toggleStar,
  toggleFullArticle,
  openOriginal,
  refresh: refreshFeeds,
  focusSearch: () => byId("search").focus(),
  closeArticle,
};

function handleKey(event) {
  const isBlocked = event.target.matches("input, textarea")
    || document.querySelector("dialog[open]") !== null;
  const action = findKeyAction(event, isBlocked);
  if (action) {
    event.preventDefault(); // otherwise "/" is typed into the search field
    ACTIONS[action]();
  }
}

function searchSoon() {
  clearTimeout(searchTimer);
  searchTimer = setTimeout(() => {
    state.search = byId("search").value.trim();
    reloadList();
  }, SEARCH_DELAY_MS);
}

function connectEvents() {
  byId("add-form").addEventListener("submit", addFeed);
  byId("search").addEventListener("input", searchSoon);
  byId("refresh").addEventListener("click", refreshFeeds);
  byId("mark-all").addEventListener("click", markAllRead);
  byId("show-new").addEventListener("click", reloadList);
  byId("more").addEventListener("click",
    () => attempt(() => loadArticles(true)));
  byId("back").addEventListener("click", closeArticle);
  byId("star").addEventListener("click", toggleStar);
  byId("full").addEventListener("click", toggleFullArticle);
  byId("save-wiki").addEventListener("click", saveToWiki);
  byId("keep-unread").addEventListener("click", keepUnread);
  byId("unsubscribe").addEventListener("click", askToUnsubscribe);
  byId("confirm").addEventListener("close", unsubscribe);
  byId("folder").addEventListener("click", openFolderDialog);
  byId("folder-dialog").addEventListener("close", moveToFolder);
  document.addEventListener("keydown", handleKey);
}

connectEvents();
connectTools({
  attempt,
  getOverview: () => state.overview,
  reload: reloadView,
  poll,
});
await start();
poll();
