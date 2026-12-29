// Turns the HTML of an article, which anyone may have written, into elements
// that are safe to show. Only what is listed here is kept.

const ALLOWED_TAGS = new Set([
  "a", "abbr", "b", "blockquote", "br", "caption", "cite", "code", "dd",
  "del", "details", "div", "dl", "dt", "em", "figcaption", "figure", "h1",
  "h2", "h3", "h4", "h5", "h6", "hr", "i", "img", "ins", "kbd", "li",
  "mark", "ol", "p", "pre", "q", "s", "samp", "small", "span", "strong",
  "sub", "summary", "sup", "table", "tbody", "td", "tfoot", "th", "thead",
  "tr", "u", "ul", "var",
]);

// Other unknown tags are replaced by their content; these lose it too.
const DROPPED_TAGS = new Set([
  "audio", "button", "canvas", "embed", "form", "frame", "frameset", "head",
  "iframe", "input", "math", "object", "script", "select",
  "style", "svg", "template", "textarea", "title", "video",
]);

const TEXT_ATTRIBUTES = {
  img: ["alt", "title"],
  abbr: ["title"],
  td: ["colspan", "rowspan"],
  th: ["colspan", "rowspan"],
};

/** Decide what happens to a tag: "keep", "unwrap" or "drop". */
export function classifyTag(tag) {
  if (ALLOWED_TAGS.has(tag)) {
    return "keep";
  }
  return DROPPED_TAGS.has(tag) ? "drop" : "unwrap";
}

/** Return `value` as a full web address, or null if it is anything else. */
export function toSafeUrl(value, base) {
  try {
    const url = new URL(value, base);
    return ["http:", "https:"].includes(url.protocol) ? url.href : null;
  } catch {
    return null;
  }
}

function copyLink(source, copy, base) {
  const href = toSafeUrl(source.getAttribute("href") ?? "", base);
  if (href && source.hasAttribute("href")) {
    copy.href = href;
    copy.target = "_blank";
    copy.rel = "noopener noreferrer";
  }
}

/** Returns false for an image that cannot be shown. */
function copyImage(source, copy, base) {
  const src = toSafeUrl(source.getAttribute("src") ?? "", base);
  if (!src || !source.getAttribute("src")) {
    return false;
  }
  copy.loading = "lazy";
  copy.referrerPolicy = "no-referrer";
  copy.src = src;
  return true;
}

function copyElement(source, tag, base) {
  const copy = document.createElement(tag);
  for (const name of TEXT_ATTRIBUTES[tag] ?? []) {
    if (source.hasAttribute(name)) {
      copy.setAttribute(name, source.getAttribute(name));
    }
  }
  if (tag === "a") {
    copyLink(source, copy, base);
  }
  if (tag === "img" && !copyImage(source, copy, base)) {
    return null;
  }
  return copy;
}

function copyChildren(source, target, base) {
  for (const node of source.childNodes) {
    if (node.nodeType === Node.TEXT_NODE) {
      target.append(node.data);
    }
    if (node.nodeType !== Node.ELEMENT_NODE) {
      continue;
    }
    const tag = node.localName;
    const action = classifyTag(tag);
    if (action === "unwrap") {
      copyChildren(node, target, base);
    } else if (action === "keep") {
      const copy = copyElement(node, tag, base);
      if (copy) {
        target.append(copy);
        copyChildren(node, copy, base);
      }
    }
  }
}

/** Build safe content from an element of a document that is not shown. */
export function sanitizeElement(element, base) {
  const content = document.createDocumentFragment();
  copyChildren(element, content, base);
  return content;
}

/** Build safe content from `html`; `base` completes relative addresses. */
export function sanitizeHtml(html, base) {
  // Scripts do not run and images do not load in a parsed document.
  const parsed = new DOMParser().parseFromString(html, "text/html");
  return sanitizeElement(parsed.body, base);
}
