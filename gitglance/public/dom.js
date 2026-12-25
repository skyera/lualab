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

/** Build a /changes URL; `extra` may hold view=unpushed or commit=ID. */
export function buildChangesUrl(repo, extra = {}) {
  return `/changes?${new URLSearchParams({ repo, ...extra })}`;
}

/** Fill #tabs for one repo; `active` is one of the keys below. */
export function renderTabs(active, repo, view) {
  const unpushed = view.ahead > 0 ? `Unpushed ${view.ahead}` : "Unpushed";
  const tabs = [
    ["files", "Files", buildBrowseUrl(repo, "folder", "")],
    ["changes", view.dirty ? "Changes •" : "Changes", buildChangesUrl(repo)],
    ["unpushed", unpushed, buildChangesUrl(repo, { view: "unpushed" })],
  ];
  byId("tabs").replaceChildren(...tabs.map(([key, label, url]) => {
    const link = createLink("", label, url);
    if (key === active) {
      link.setAttribute("aria-current", "page");
    }
    return link;
  }));
}

const AGE_UNITS = [
  ["y", 31536000],
  ["mo", 2592000],
  ["d", 86400],
  ["h", 3600],
  ["m", 60],
];

/** Create a short age such as "3d" with the full date as its tooltip. */
export function createAge(unixSeconds) {
  const seconds = Date.now() / 1000 - unixSeconds;
  const unit = AGE_UNITS.find(([, size]) => seconds >= size);
  const text = unit ? `${Math.floor(seconds / unit[1])}${unit[0]}` : "now";
  const age = createElement("span", "age", text);
  age.title = new Date(unixSeconds * 1000).toLocaleString();
  return age;
}
