// Turns the sanitized content of an article into a page for Leaf Wiki, using
// only the Markdown that Leaf Wiki shows.

import { formatDate } from "./format.js";

const ELEMENT = 1;
const TEXT = 3;

const WIKI_FOLDER = "Articles";
const MAX_NAME_BYTES = 180;

const EMPHASIS = {
  b: "**", strong: "**", i: "*", em: "*", cite: "*", del: "~~", s: "~~",
};
const CODE_TAGS = new Set(["code", "kbd", "samp"]);
const BLOCK_TAGS = new Set([
  "blockquote", "caption", "dd", "details", "div", "dl", "dt", "figcaption",
  "figure", "h1", "h2", "h3", "h4", "h5", "h6", "hr", "li", "ol", "p", "pre",
  "summary", "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul",
]);

const getElements = (node) =>
  [...node.childNodes].filter((child) => child.nodeType === ELEMENT);

// ---------------------------------------------------------------------------
// Text
// ---------------------------------------------------------------------------

/** Put a backslash before characters that Markdown would act on. */
function escapeText(text) {
  return text
    .replace(/[\\`*[\]]/g, "\\$&")
    .replace(/~(?=~)|(?<=~)~/g, "\\~")
    .replace(/(?<![\p{L}\p{N}])_|_(?![\p{L}\p{N}])/gu, "\\_")
    .replace(/(^|\s)#/g, "$1\\#");
}

/** Escape what has a meaning only at the start of a line. */
function escapeLineStarts(text) {
  return text
    .replace(/^([-+])(?=\s)|^(-)(?=-{2,}$)|^(>)/gm, "\\$&")
    .replace(/^(\d+)([.)])(?=\s)/gm, "$1\\$2");
}

function readPlainText(node) {
  if (node.nodeType === TEXT) {
    return node.data;
  }
  return node.localName === "br" ? "\n"
    : [...(node.childNodes ?? [])].map(readPlainText).join("");
}

/** Return a run of backticks that is longer than any in `text`. */
function chooseFence(text, minLength) {
  const longest = Math.max(0,
    ...(text.match(/`+/g) ?? []).map((run) => run.length));
  return "`".repeat(Math.max(minLength, longest + 1));
}

function writeCode(node) {
  const text = readPlainText(node).replace(/\s+/g, " ").trim();
  const fence = chooseFence(text, 1);
  const space = /^`|`$/.test(text) ? " " : "";
  return text && fence + space + text + space + fence;
}

/** Labels of links cannot contain brackets, not even escaped ones. */
function writeLink(label, address) {
  const text = label.replace(/\\?\[/g, "(").replace(/\\?\]/g, ")")
    .replace(/\s+/g, " ").trim();
  const target = address.replaceAll("(", "%28").replaceAll(")", "%29")
    .replaceAll(" ", "%20");
  return text && `[${text}](${target})`;
}

function describeImage(node) {
  const alt = (node.getAttribute("alt") ?? "").trim();
  return alt ? `Image: ${escapeText(alt)}` : "Image";
}

function writeEmphasis(node, marker, isInLink) {
  const text = writeInline(node, isInLink);
  const inner = text.trim();
  if (!inner || inner.includes(marker[0]) || inner.includes("\n\n")) {
    return text; // the marker would end too early
  }
  const start = text.slice(0, text.indexOf(inner));
  const end = text.slice(start.length + inner.length);
  return start + marker + inner + marker + end;
}

function writeInlineElement(node, isInLink) {
  const tag = node.localName;
  if (tag === "br") {
    return "\n";
  }
  if (tag === "img") {
    // Leaf Wiki shows only its own images, so others become links.
    const label = describeImage(node);
    return isInLink ? label : writeLink(label, node.getAttribute("src"));
  }
  if (CODE_TAGS.has(tag)) {
    return writeCode(node);
  }
  if (Object.hasOwn(EMPHASIS, tag)) {
    return writeEmphasis(node, EMPHASIS[tag], isInLink);
  }
  const address = tag === "a" ? node.getAttribute("href") : null;
  return address && !isInLink
    ? writeLink(writeInline(node, true), address)
    : writeInline(node, isInLink);
}

function writeInline(node, isInLink = false) {
  return [...node.childNodes].map((child) => {
    if (child.nodeType === TEXT) {
      return escapeText(child.data.replace(/\s+/g, " "));
    }
    return child.nodeType === ELEMENT
      ? writeInlineElement(child, isInLink) : "";
  }).join("");
}

function tidyLines(text) {
  return text.replace(/ {2,}/g, " ").replace(/ ?\n ?/g, "\n")
    .replace(/\n{3,}/g, "\n\n").trim();
}

const writeLine = (node) => tidyLines(writeInline(node)).replace(/\n+/g, " ");

// ---------------------------------------------------------------------------
// Blocks
// ---------------------------------------------------------------------------

function indent(text, prefix, firstPrefix) {
  return text.split("\n").map((line, index) => {
    if (index === 0) {
      return firstPrefix + line;
    }
    return line ? prefix + line : prefix.trimEnd();
  }).join("\n");
}

function writeList(node) {
  const isOrdered = node.localName === "ol";
  return getElements(node).map((item, index) => {
    const marker = isOrdered ? `${index + 1}. ` : "- ";
    const text = collectBlocks(item).reduce((joined, block) => {
      const isList = /^(- |\d+\. )/.test(block);
      return joined ? joined + (isList ? "\n" : "\n\n") + block : block;
    }, "");
    return text && indent(text, " ".repeat(marker.length), marker);
  }).filter(Boolean).join("\n");
}

function writePreformatted(node) {
  const text = readPlainText(node).replace(/\s+$/, "");
  const fence = chooseFence(text, 3);
  return text && `${fence}\n${text}\n${fence}`;
}

function findRows(node) {
  return getElements(node).flatMap((child) =>
    child.localName === "tr" ? [child] : findRows(child));
}

/** Old pages use tables for layout; those are not written as tables. */
function isDataTable(rows) {
  return rows.length > 1 && rows.some((row) => getElements(row).length > 1)
    && rows.every((row) => getElements(row).every((cell) =>
      collectBlocks(cell).length <= 1
        && !getElements(cell).some((child) =>
          ["pre", "table", "ul", "ol"].includes(child.localName))));
}

function writeTable(node) {
  const rows = findRows(node);
  if (!isDataTable(rows)) {
    return rows.flatMap((row) => getElements(row)).flatMap(collectBlocks)
      .join("\n\n");
  }
  const cells = rows.map((row) => getElements(row).map(
    (cell) => writeLine(cell).replaceAll("|", "\\|")));
  const width = Math.max(...cells.map((row) => row.length));
  const lines = cells.map((row) =>
    `| ${Array.from({ length: width }, (_, i) => row[i] ?? "").join(" | ")} |`);
  lines.splice(1, 0, `|${" --- |".repeat(width)}`);
  return lines.join("\n");
}

function writeHeading(node) {
  const text = writeLine(node);
  return text && `${"#".repeat(Number(node.localName[1]))} ${text}`;
}

const BLOCK_WRITERS = {
  h1: writeHeading,
  h2: writeHeading,
  h3: writeHeading,
  h4: writeHeading,
  h5: writeHeading,
  h6: writeHeading,
  hr: () => "---",
  ol: writeList,
  ul: writeList,
  pre: writePreformatted,
  table: writeTable,
  blockquote: (node) => {
    const text = collectBlocks(node).join("\n\n");
    return text && indent(text, "> ", "> ");
  },
};

/** Report whether an element contains a block, such as a <span> with a <p>. */
function hasBlock(node) {
  return BLOCK_TAGS.has(node.localName)
    || (node.localName !== "a" && getElements(node).some(hasBlock));
}

/** Return the blocks of Markdown for the content of `node`. */
function collectBlocks(node) {
  const blocks = [];
  let inline = [];
  const addBlock = (text) => {
    if (text) {
      blocks.push(text);
    }
  };
  const endParagraph = () => {
    addBlock(escapeLineStarts(tidyLines(
      writeInline({ childNodes: inline }))));
    inline = [];
  };
  for (const child of node.childNodes) {
    if (child.nodeType !== ELEMENT || !hasBlock(child)) {
      inline.push(child);
      continue;
    }
    endParagraph();
    const write = BLOCK_WRITERS[child.localName];
    if (write) {
      addBlock(write(child));
    } else {
      blocks.push(...collectBlocks(child));
    }
  }
  endParagraph();
  return blocks;
}

/** Return the content of a sanitized element as Markdown. */
export function toMarkdown(element) {
  return collectBlocks(element).join("\n\n");
}

// ---------------------------------------------------------------------------
// Wiki Pages
// ---------------------------------------------------------------------------

function truncateBytes(text, maxBytes) {
  const encoder = new TextEncoder();
  let result = "";
  let size = 0;
  for (const character of text) {
    size += encoder.encode(character).length;
    if (size > maxBytes) {
      break;
    }
    result += character;
  }
  return result;
}

/** Return the page name for a title, without what Leaf Wiki refuses. */
export function chooseWikiPageName(title) {
  const cleaned = title.replace(/[\p{Cc}\\/:#[\]|<>"?*]+/gu, " ")
    .replace(/\s+/g, " ").replace(/^[. ]+/, "");
  const name = truncateBytes(cleaned, MAX_NAME_BYTES).replace(/[. ]+$/, "");
  const isReserved = /^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)/i.test(name)
    || name.endsWith(".attachments");
  return `${WIKI_FOLDER}/${name || "Untitled"}${isReserved ? " article" : ""}`;
}

/** Return the id and Markdown of a page with an article and its source. */
export function buildWikiPage(article, contentElement) {
  const source = [
    article.feed_title, article.author, formatDate(article.published),
  ].filter(Boolean).join(" · ");
  const parts = [
    `# ${escapeText(article.title)}`,
    article.link ? writeLink("Original article", article.link) : "",
    escapeText(source),
    "---",
    toMarkdown(contentElement),
  ];
  return {
    id: chooseWikiPageName(article.title),
    content: `${parts.filter(Boolean).join("\n\n")}\n`,
  };
}
