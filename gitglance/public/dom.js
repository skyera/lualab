// Small DOM helpers shared by the gitglance pages.

export const byId = (id) => document.getElementById(id);

/** Create an element whose content is plain text, never markup. */
export function createElement(tag, className, text) {
  const element = document.createElement(tag);
  element.className = className;
  element.textContent = text ?? "";
  return element;
}

export function createLink(className, text, href) {
  const link = createElement("a", className, text);
  link.href = href;
  return link;
}

/** Fetch JSON; an expired login opens the login page instead. */
export async function fetchJson(url, signal) {
  const response = await fetch(url, { signal });
  if (response.status === 401) {
    location.assign("/login");
  }
  if (!response.ok) {
    throw new Error((await response.text()).trim());
  }
  return response.json();
}

/** Build a /browse URL. `kind` is "folder" or "file". */
export function buildBrowseUrl(repo, kind, path) {
  const query = new URLSearchParams({ repo });
  if (path !== "") {
    query.set(kind, path);
  }
  return `/browse?${query}`;
}

export function buildChangesUrl(repo) {
  return `/changes?${new URLSearchParams({ repo })}`;
}

/** Fill #tabs for one repo; `active` is "files" or "changes". */
export function renderTabs(active, repo, view) {
  const tabs = [
    ["files", "Files", buildBrowseUrl(repo, "folder", "")],
    ["changes", view.dirty ? "Changes •" : "Changes", buildChangesUrl(repo)],
  ];
  byId("tabs").replaceChildren(...tabs.map(([key, label, url]) => {
    const link = createLink("", label, url);
    if (key === active) {
      link.setAttribute("aria-current", "page");
    }
    return link;
  }));
}
