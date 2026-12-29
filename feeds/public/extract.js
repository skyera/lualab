// Finds the article in a web page. No rule fits every page, so these are
// guesses: remove what is probably not text of the article, then take the
// smallest element that holds most of the rest.
//
// The page is changed, so give a copy that is not shown.

const ELEMENT = 1;
const TEXT = 3;

const MIN_ARTICLE_LENGTH = 140;
const MIN_ARTICLE_SHARE = 0.4; // of the page's text, to trust its <article>
const MIN_CHILD_SHARE = 0.85; // of an element's text, to drop the rest of it
const CHARSET_SCAN_BYTES = 4096;

const HIDDEN_TAGS = new Set(["script", "style", "svg", "template"]);
const CLUTTER_TAGS = new Set([
  "aside", "button", "dialog", "footer", "form", "iframe", "nav", "noscript",
  "select",
]);
const CLUTTER_ROLES = new Set([
  "banner", "complementary", "contentinfo", "dialog", "navigation", "search",
]);
const CLUTTER_NAME = new RegExp("(^|[\\s_-])("
  + "ads?|advert\\w*|breadcrumbs?|comments?|cookies?|disqus\\w*|footer|menu|"
  + "nav|navbar|newsletter|pagination|popup|promo|recommend\\w*|related|"
  + "share|sharing|sidebar|social|sponsor\\w*|subscribe|widget"
  + ")($|[\\s_-])", "i");
// Names say little about other elements, and "comment" may be in code.
const NAMED_TAGS = new Set([
  "details", "div", "header", "ol", "section", "ul",
]);
const CODE_TAGS = new Set(["code", "pre"]);
const CONTAINER_TAGS = new Set([
  "article", "body", "center", "div", "form", "main", "noscript", "section",
  "table", "tbody", "td", "tr",
]);
const LAZY_SOURCES = ["data-src", "data-original", "data-lazy-src"];

const getElements = (node) =>
  [...node.childNodes].filter((child) => child.nodeType === ELEMENT);

/** Return a Map from each element to the length of its text, minus links. */
function measureText(root) {
  const lengths = new Map();
  const measure = (element) => {
    let length = 0;
    for (const child of element.childNodes) {
      if (child.nodeType === TEXT) {
        length += child.data.replace(/\s+/g, " ").trim().length;
      } else if (child.nodeType === ELEMENT) {
        length += measure(child);
      }
    }
    lengths.set(element, length);
    const isCounted = element.localName !== "a"
      && !HIDDEN_TAGS.has(element.localName);
    return isCounted ? length : 0;
  };
  measure(root);
  return lengths;
}

function hasClutterName(element) {
  const names = `${element.getAttribute("class") ?? ""} `
    + (element.getAttribute("id") ?? "");
  const words = names.replace(/([a-z])([A-Z])/g, "$1 $2"); // "CommentBox"
  return NAMED_TAGS.has(element.localName) && CLUTTER_NAME.test(words);
}

function isClutter(element) {
  return CLUTTER_TAGS.has(element.localName)
    || CLUTTER_ROLES.has(element.getAttribute("role"))
    || element.getAttribute("hidden") !== null
    || element.getAttribute("aria-hidden") === "true"
    || hasClutterName(element);
}

function removeClutter(root) {
  const lengths = measureText(root);
  const pageLength = lengths.get(root);
  const clean = (element) => {
    for (const child of getElements(element)) {
      // Some pages have all of their text in a <form>, or in an element with
      // a name such as "with-sidebar".
      const isMostOfPage = lengths.get(child) > pageLength / 2;
      if (HIDDEN_TAGS.has(child.localName)
        || (isClutter(child) && !isMostOfPage)) {
        child.remove();
      } else if (!CODE_TAGS.has(child.localName)) {
        clean(child);
      }
    }
  };
  clean(root);
}

function findLargest(elements, lengths) {
  return elements.reduce((largest, element) =>
    !largest || lengths.get(element) > lengths.get(largest)
      ? element : largest, null);
}

/** Return the element that the page itself marks as its article, if any. */
function findMarkedArticle(lengths, pageLength) {
  for (const tag of ["article", "main"]) {
    const marked = [...lengths.keys()].filter(
      (element) => element.localName === tag);
    const largest = findLargest(marked, lengths);
    if (largest && lengths.get(largest) >= pageLength * MIN_ARTICLE_SHARE) {
      return largest;
    }
  }
  return null;
}

function findContent(root, lengths) {
  let content = findMarkedArticle(lengths, lengths.get(root)) ?? root;
  for (;;) {
    const child = findLargest(getElements(content).filter(
      (element) => CONTAINER_TAGS.has(element.localName)), lengths);
    if (!child
      || lengths.get(child) < lengths.get(content) * MIN_CHILD_SHARE) {
      return content;
    }
    content = child;
  }
}

function findDescendants(element, tag) {
  return getElements(element).flatMap((child) => [
    ...(child.localName === tag ? [child] : []),
    ...findDescendants(child, tag),
  ]);
}

/** Pages that load images late keep the address in another attribute. */
function repairImages(content) {
  for (const image of findDescendants(content, "img")) {
    const source = LAZY_SOURCES.map((name) => image.getAttribute(name))
      .find(Boolean);
    if (source) {
      image.setAttribute("src", source);
    }
  }
}

/** Return the element with the article in the body of a page, or null. */
export function extractContent(body) {
  removeClutter(body);
  const lengths = measureText(body);
  const content = findContent(body, lengths);
  if (lengths.get(content) < MIN_ARTICLE_LENGTH) {
    return null;
  }
  repairImages(content);
  const headings = findDescendants(content, "h1");
  if (headings.length === 1) {
    headings[0].remove(); // the reader shows the title itself
  }
  return content;
}

/** Return the name of a page's text encoding. */
export function findCharset(contentType, bytes) {
  if (bytes[0] === 0xef && bytes[1] === 0xbb && bytes[2] === 0xbf) {
    return "utf-8";
  }
  const start = new TextDecoder("latin1")
    .decode(bytes.subarray(0, CHARSET_SCAN_BYTES));
  const match = contentType.match(/charset\s*=\s*["']?([\w-]+)/i)
    ?? start.match(/<meta[^>]+charset\s*=\s*["']?\s*([\w-]+)/i);
  return match ? match[1] : "utf-8";
}
