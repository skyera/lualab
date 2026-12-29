// Text for dates and counts. These functions do not touch the page.

const AGE_UNITS = [
  ["y", 31536000],
  ["mo", 2592000],
  ["d", 86400],
  ["h", 3600],
  ["m", 60],
];

/** Return a short age such as "3d" for two times in Unix seconds. */
export function formatAge(unixSeconds, nowSeconds) {
  const seconds = nowSeconds - unixSeconds;
  const unit = AGE_UNITS.find(([, size]) => seconds >= size);
  return unit ? `${Math.floor(seconds / unit[1])}${unit[0]}` : "now";
}

export function formatDate(unixSeconds) {
  return new Date(unixSeconds * 1000).toLocaleString([], {
    dateStyle: "medium",
    timeStyle: "short",
  });
}

/** Describe an empty list. */
export function describeEmptyList(state, feedCount) {
  if (state.search !== "") {
    return `Nothing matches "${state.search}".`;
  }
  if (feedCount === 0) {
    return "Add the address of a feed or website, or pick a suggested one.";
  }
  if (state.view === "unread") {
    return "You have read everything.";
  }
  return state.view === "starred" ? "No starred articles." : "No articles.";
}

export function describeMuted(count) {
  if (count === 0) {
    return "No articles are hidden now.";
  }
  return count === 1 ? "1 article is hidden now."
    : `${count} articles are hidden now.`;
}

export function describeFeed(feed, nowSeconds) {
  if (feed.is_busy) {
    return "Refreshing...";
  }
  if (feed.error) {
    return `Last refresh failed: ${feed.error}`;
  }
  if (!feed.checked_at) {
    return "Not refreshed yet";
  }
  const age = formatAge(feed.checked_at, nowSeconds);
  return age === "now" ? "Refreshed just now" : `Refreshed ${age} ago`;
}
