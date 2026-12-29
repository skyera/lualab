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

/** Split feeds into folders, by name, and feeds without a folder. */
export function groupByFolder(feeds) {
  const folders = new Map();
  for (const feed of feeds.filter((candidate) => candidate.folder)) {
    const folder = folders.get(feed.folder)
      ?? { name: feed.folder, unread: 0, feeds: [] };
    folder.unread += feed.unread;
    folder.feeds.push(feed);
    folders.set(feed.folder, folder);
  }
  return {
    folders: [...folders.values()].sort(
      (left, right) => left.name.localeCompare(right.name)),
    loose: feeds.filter((feed) => !feed.folder),
  };
}

function countFeeds(count) {
  return count === 1 ? "1 feed" : `${count} feeds`;
}

/** Say what an import did with the feeds of a file. */
export function describeImport({ added, known, invalid }) {
  const sentences = [`Added ${countFeeds(added)}.`];
  if (known > 0) {
    sentences.push(`You already follow ${countFeeds(known)}.`);
  }
  if (invalid > 0) {
    sentences.push(`Skipped ${countFeeds(invalid)} without a web address.`);
  }
  return sentences.join(" ");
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
