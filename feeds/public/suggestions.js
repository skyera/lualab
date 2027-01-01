// Sites that the reader follows by itself, once each. The Suggested page shows
// them too, to follow one again. To change them, edit this list; sites with
// the same topic are shown together.

export const SUGGESTIONS = [
  {
    topic: "News",
    name: "Hacker News",
    url: "https://news.ycombinator.com/rss",
    description: "Popular tech links",
  },
  {
    topic: "News",
    name: "Lobsters",
    url: "https://lobste.rs/rss",
    description: "Smaller, more programming-focused",
  },
  {
    topic: "News",
    name: "Ars Technica",
    url: "https://feeds.arstechnica.com/arstechnica/index",
    description: "Tech news",
  },
  {
    topic: "Programming",
    name: "Stack Overflow Blog",
    url: "https://stackoverflow.blog/feed/",
    description: "Articles on software development",
  },
  {
    topic: "Programming",
    name: "GitHub Blog",
    url: "https://github.blog/feed/",
    description: "GitHub news and engineering",
  },
  {
    topic: "Programming",
    name: "Simon Willison",
    url: "https://simonwillison.net/atom/everything/",
    description: "AI and developer tools",
  },
  {
    topic: "Programming",
    name: "Julia Evans",
    url: "https://jvns.ca/atom.xml",
    description: "Clear explanations of how things work",
  },
  {
    topic: "Systems",
    name: "LWN",
    url: "https://lwn.net/headlines/rss",
    description: "Linux and open source",
  },
  {
    topic: "Systems",
    name: "The Old New Thing",
    url: "https://devblogs.microsoft.com/oldnewthing/feed",
    description: "Windows internals",
  },
  {
    topic: "Hardware and science",
    name: "Hackaday",
    url: "https://hackaday.com/blog/feed/",
    description: "Electronics and hardware projects",
  },
  {
    topic: "Hardware and science",
    name: "Quanta Magazine",
    url: "https://www.quantamagazine.org/feed/",
    description: "Maths and science",
  },
  {
    topic: "中文",
    name: "阮一峰",
    url: "https://www.ruanyifeng.com/blog/atom.xml",
    description: "Weekly tech roundup in Chinese",
  },
  {
    topic: "中文",
    name: "V2EX",
    url: "https://www.v2ex.com/index.xml",
    description: "Chinese forum for developers",
  },
];

/** Reduce an address to what identifies the feed. */
function simplifyUrl(url) {
  return url.replace(/^https?:\/\/(www\.)?/, "").replace(/\/$/, "");
}

/**
 * Return the suggestions as [{ topic, sites }]. A site has isFollowed set
 * when `feeds`, the current subscriptions, contain it.
 */
export function groupSuggestions(feeds) {
  const followed = new Set(feeds.map((feed) => simplifyUrl(feed.url)));
  const groups = new Map();
  for (const site of SUGGESTIONS) {
    if (!groups.has(site.topic)) {
      groups.set(site.topic, { topic: site.topic, sites: [] });
    }
    const isFollowed = followed.has(simplifyUrl(site.url));
    groups.get(site.topic).sites.push({ ...site, isFollowed });
  }
  return [...groups.values()];
}
