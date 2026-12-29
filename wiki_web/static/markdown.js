/* Safe Markdown subset: construct DOM nodes; never interpret raw HTML. */
"use strict";
const WikiMarkdown = (() => {
  function resolve(source, raw) {
    let [name, ...anchors] = raw.split("#");
    name = name.replaceAll(":", "/").replace(/^\//, "");
    if (!name && anchors.length)
      return { id: source, anchor: anchors.join("#") };
    if (name.startsWith("./") || name.startsWith("../")) {
      const parts = source.split("/").slice(0, -1);
      for (const part of name.split("/")) {
        if (part === "..") {
          if (!parts.length) return null;
          parts.pop();
        } else if (part && part !== ".") parts.push(part);
      }
      name = parts.join("/");
    }
    const parts = name.split("/");
    if (
      !name ||
      parts.length > 16 ||
      parts.some(
        (p) =>
          !p ||
          p.startsWith(".") ||
          p.trim() !== p ||
          p.endsWith(".attachments"),
      ) ||
      /[\x00-\x1f\x7f\\:#\[\]|]/.test(name) ||
      new TextEncoder().encode(name).length > 240
    )
      return null;
    return { id: name, anchor: anchors.join("#") };
  }
  function element(tag, text) {
    const node = document.createElement(tag);
    if (text !== undefined) node.textContent = text;
    return node;
  }
  /*
   * Element id for a heading or for the text after "#" in a wiki link, so
   * "#My Heading" and "#my-heading" both work. The prefix keeps headings such
   * as "Backlinks" from colliding with the app's own element ids.
   */
  function headingId(text) {
    const slug = text
      .toLowerCase()
      .replace(/[^\p{L}\p{N}]+/gu, "-")
      .replace(/^-|-$/g, "");
    return "heading-" + slug;
  }
  // Number repeated ids: "heading-notes", "heading-notes-2", ...
  function uniqueId(id, used) {
    let result = id;
    for (let count = 2; used.has(result); count++) result = id + "-" + count;
    used.add(result);
    return result;
  }
  const TAB_WIDTH = 4;
  const CODE_INDENT = 4;
  function indentWidth(space) {
    let width = 0;
    for (const char of space)
      width += char === "\t" ? TAB_WIDTH - (width % TAB_WIDTH) : 1;
    return width;
  }
  function listMarkerWidth(rest) {
    const match = rest.match(/^([-*+]|\d+[.)])(\s+)\S/);
    if (!match) return 0;
    const spaces = match[2].length;
    // Extra spaces belong to the item's text, not to its indentation.
    return match[1].length + (spaces <= CODE_INDENT ? spaces : 1);
  }
  // Two columns past the marker is enough to stay inside an item, so "1. a"
  // followed by "  - b" still nests.
  function closeItems(items, indent) {
    while (items.length) {
      const item = items.at(-1);
      if (indent >= Math.min(item.content, item.marker + 2)) return;
      items.pop();
    }
  }
  /*
   * Classify each line as "blank", "code", "fence", "item" or "text", with its
   * list depth and the indentation (base) of its enclosing item. Keep in step
   * with lines.lua, where fence markers count as code; tests/line_cases.json
   * covers both.
   */
  function scan(lines) {
    const items = [];
    let fence = null;
    return lines.map((raw) => {
      const line = raw.replace(/\r$/, "");
      const [, space, rest] = line.match(/^([ \t]*)([^]*)$/);
      const indent = indentWidth(space);
      const entry = (kind, base) => ({
        kind,
        base,
        indent,
        rest,
        depth: items.length,
      });
      if (fence) {
        const marker = rest.match(/^(`+|~+)\s*$/)?.[1];
        const closes =
          indent - fence.base < CODE_INDENT &&
          marker?.[0] === fence.marker[0] &&
          marker.length >= fence.marker.length;
        const { base } = fence;
        if (closes) fence = null;
        return entry(closes ? "fence" : "code", base);
      }
      if (!rest) return entry("blank", items.at(-1)?.content || 0);
      closeItems(items, indent);
      const base = items.at(-1)?.content || 0;
      if (indent - base >= CODE_INDENT) return entry("code", base);
      const marker = rest.match(/^(`{3,}|~{3,})/)?.[1];
      if (marker) {
        fence = { marker, base };
        return entry("fence", base);
      }
      const width = listMarkerWidth(rest);
      if (!width) return entry("text", base);
      items.push({ marker: indent, content: indent + width });
      return entry("item", base);
    });
  }
  // Remove up to `columns` of leading whitespace, expanding partial tabs.
  function dedent(line, columns) {
    const space = line.match(/^[ \t]*/)[0];
    return (
      " ".repeat(Math.max(0, indentWidth(space) - columns)) +
      line.slice(space.length)
    );
  }
  // Underscores inside names such as snake_case are not emphasis.
  function outsideWords(part) {
    return {
      source: `(?<![\\p{L}\\p{N}_])${part.source}(?![\\p{L}\\p{N}_])`,
    };
  }
  /*
   * Inline Markdown, tried in this order at each position. Strong and
   * emphasized text exclude their own marker so matching stays linear.
   */
  const INLINE_SOURCE = [
    /\\(?<escaped>[!-\/:-@\[-`\{-~])/,
    /(?<ticks>`+)(?<code>[\s\S]*?)\k<ticks>/,
    /!\[(?<alt>[^\]]*)\]\((?<source>[^)\s]+)\)/,
    /\[\[(?<wiki>[^\]]+)\]\]/,
    /\[(?<label>[^\[\]]+)\]\((?<href>(?:[^()\s]|\([^()\s]*\))+)\)/,
    /(?<![\p{L}\p{N}])(?<url>https?:\/\/[^\s<>]+)/,
    /~~(?=\S)(?<deleted>(?:[^~]|~(?!~))+)(?<=\S)~~/,
    /\*\*(?=\S)(?<strong>(?:[^*]|\*(?!\*)|\*(?=\*\*(?!\*)))+)(?<=\S)\*\*/,
    outsideWords(/__(?=\S)(?<strong2>(?:[^_]|_(?!_))+)(?<=\S)__/u),
    /\*(?=[^\s*])(?<em>(?:[^*]|\*\*[^*]+\*\*)+)(?<=\S)\*/,
    outsideWords(/_(?=[^\s_])(?<em2>(?:[^_]|(?<=\w)_(?=\w))+)(?<=\S)_/u),
  ]
    .map((part) => part.source)
    .join("|");
  function inlinePattern() {
    return new RegExp(INLINE_SOURCE, "gu");
  }
  // Return the tag and text of a formatted span, or null for other matches.
  function formattedSpan({ deleted, strong, strong2, em, em2 }) {
    if (deleted !== undefined) return { tag: "del", text: deleted };
    if (strong ?? strong2) return { tag: "strong", text: strong ?? strong2 };
    if (em ?? em2) return { tag: "em", text: em ?? em2 };
    return null;
  }
  // Drop punctuation that ends a sentence rather than the address.
  function trimUrl(url) {
    for (;;) {
      const last = url.at(-1);
      const isExtraBracket =
        last === ")" && url.split(")").length > url.split("(").length;
      if (!isExtraBracket && !/[.,:;!?'"*_~]/.test(last)) return url;
      url = url.slice(0, -1);
    }
  }
  // Resolve a Markdown link to another page's file, such as "../Notes.md#Part".
  function resolveFile(source, href) {
    const [file, ...rest] = href.split("#");
    if (!file && rest.length) return resolve(source, href);
    let name;
    try {
      name = decodeURIComponent(file);
    } catch (_) {
      return null;
    }
    if (!name.endsWith(".md") || name.includes(":")) return null;
    name = name.slice(0, -3);
    name = name.startsWith("/") ? name.slice(1) : "./" + name;
    const resolved = resolve(source, name);
    return resolved && { id: resolved.id, anchor: rest.join("#") };
  }
  function imageFile(page, target) {
    const folder = page.split("/").at(-1) + ".attachments/";
    const file = target.startsWith(folder) ? target.slice(folder.length) : "";
    return /^[\w-]+\.(png|jpg|gif|webp)$/.test(file) ? file : null;
  }
  function imageOptions(text) {
    const match = text.match(
      /^\{width=(small|medium|full)(?: caption=("(?:\\.|[^"\\])*"))?\}/,
    );
    if (!match)
      return {
        length: 0,
        width: "full",
        caption: "",
        error: text.startsWith("{width=")
          ? "Unrecognized or malformed image options"
          : undefined,
      };
    try {
      const caption = match[2] ? JSON.parse(match[2]) : "";
      if (caption.length > 500)
        throw new Error("Caption exceeds 500 characters");
      return { length: match[0].length, width: match[1], caption };
    } catch (error) {
      return { length: 0, width: "full", caption: "", error: error.message };
    }
  }
  // Add the images in `text`, which begins at `start` in the page, to `items`.
  function collectImages(text, start, page, items) {
    const pattern = inlinePattern();
    let match;
    while ((match = pattern.exec(text))) {
      const { alt, source } = match.groups;
      const span = formattedSpan(match.groups);
      if (span) {
        const margin = (match[0].length - span.text.length) / 2;
        collectImages(span.text, start + match.index + margin, page, items);
      }
      if (alt === undefined || !imageFile(page, source)) continue;
      const options = imageOptions(text.slice(pattern.lastIndex));
      items.push({
        start: start + match.index,
        end: start + pattern.lastIndex + options.length,
        base: match[0],
        alt,
        target: source,
        file: imageFile(page, source),
        options,
      });
      pattern.lastIndex += options.length;
    }
  }
  function images(text, page) {
    const items = [];
    let offset = 0,
      chunk = "",
      chunkStart = 0;
    function flush() {
      collectImages(chunk, chunkStart, page, items);
      chunk = "";
    }
    const lines = text.split("\n");
    const entries = scan(lines);
    for (const [index, raw] of lines.entries()) {
      const line = raw.replace(/\r$/, "");
      if (!["item", "text"].includes(entries[index].kind)) flush();
      else {
        const block = /^(#{1,6}\s+|\s*(?:[-*]|\d+\.)\s+| {0,3}>)/.test(line);
        if (block) flush();
        if (!chunk) chunkStart = offset;
        chunk += raw + "\n";
        if (block) flush();
      }
      offset += raw.length + 1;
    }
    flush();
    return items;
  }
  function pageLink(resolved, label, { pages, navigate }) {
    const node = element("a", label);
    const anchor = resolved.anchor && headingId(resolved.anchor);
    node.href = "#page=" + encodeURIComponent(resolved.id);
    node.dataset.wikiPage = resolved.id;
    node.dataset.wikiAnchor = anchor;
    if (!pages.has(resolved.id)) {
      node.className = "missing";
      node.title = "Create this page";
    }
    node.addEventListener("click", (event) => {
      event.preventDefault();
      navigate(resolved.id, anchor);
    });
    return node;
  }
  function wikiLink(body, context) {
    const separator = body.indexOf("|");
    const address = separator < 0 ? body : body.slice(0, separator);
    const label = separator < 0 ? address : body.slice(separator + 1);
    const resolved = resolve(context.page, address);
    return resolved
      ? pageLink(resolved, label, context)
      : element("span", "[[" + body + "]]");
  }
  function webLink(address) {
    const node = element("a");
    node.href = address;
    node.target = "_blank";
    node.rel = "noopener noreferrer";
    return node;
  }
  function markdownLink(label, href, context) {
    let node;
    if (/^(https?:\/\/|mailto:)/i.test(href)) node = webLink(href);
    else {
      const resolved = resolveFile(context.page, href);
      node = resolved
        ? pageLink(resolved, undefined, context)
        : element("span");
    }
    inline(label, node, { ...context, isInLink: true });
    return node;
  }
  // Create the node for an image and any options that follow it.
  function imageNode(alt, source, following, page) {
    const file = imageFile(page, source);
    if (!file)
      return {
        node: element("span", "[Unsupported image path: " + source + "]"),
        length: 0,
      };
    const image = element("img");
    image.alt = alt;
    image.loading = "lazy";
    image.src = "/api/attachment?" + new URLSearchParams({ page, file });
    const options = imageOptions(following);
    if (options.error) image.title = "Invalid image options: " + options.error;
    if (!options.length) return { node: image, length: 0 };
    const node = element("span");
    node.className = "wiki-image image-" + options.width;
    node.setAttribute("role", "figure");
    node.append(image);
    if (options.caption) {
      const caption = element("span", options.caption);
      caption.className = "image-caption";
      node.append(caption);
      node.setAttribute("aria-label", options.caption);
    }
    return { node, length: options.length };
  }
  /*
   * Create the node for one inline match. `length` is how much of the text it
   * covers when that differs from the match.
   */
  function inlineNode(match, text, context) {
    const { escaped, code, alt, source, wiki, label, href, url } = match.groups;
    if (escaped) return { node: document.createTextNode(escaped) };
    if (code !== undefined) return { node: element("code", code) };
    if (alt !== undefined) {
      const following = text.slice(match.index + match[0].length);
      const image = imageNode(alt, source, following, context.page);
      return { node: image.node, length: match[0].length + image.length };
    }
    if (wiki) return { node: wikiLink(wiki, context) };
    if (label) return { node: markdownLink(label, href, context) };
    if (url) {
      const address = trimUrl(url);
      const node = context.isInLink ? element("span") : webLink(address);
      node.textContent = address;
      return { node, length: address.length };
    }
    const span = formattedSpan(match.groups);
    const node = element(span.tag);
    inline(span.text, node, context);
    return { node };
  }
  // Append `text` to `target`, rendering inline Markdown.
  function inline(text, target, context) {
    const pattern = inlinePattern();
    let start = 0,
      match;
    const appendText = (end) => {
      if (end > start)
        target.append(document.createTextNode(text.slice(start, end)));
    };
    while ((match = pattern.exec(text))) {
      const { node, length } = inlineNode(match, text, context);
      appendText(match.index);
      target.append(node);
      start = match.index + (length ?? match[0].length);
      pattern.lastIndex = start;
    }
    appendText(text.length);
  }
  // Keep pipes in escapes, code spans, and wiki-link labels inside their cell.
  function table_row(line) {
    if (!line.includes("|")) return null;
    const cells = [];
    let cell = "",
      separators = 0;
    const text = line.trim();
    for (let index = 0; index < text.length; index++) {
      if (text[index] === "\\" && index + 1 < text.length) {
        const next = text[++index];
        cell += next === "|" ? next : "\\" + next;
      } else if (text[index] === "`") {
        const run = text.slice(index).match(/^`+/)[0];
        let end = index + run.length;
        while ((end = text.indexOf(run, end)) !== -1) {
          if (text[end - 1] !== "`" && text[end + run.length] !== "`") break;
          end += run.length;
        }
        if (end !== -1) {
          cell += text.slice(index, end + run.length);
          index = end + run.length - 1;
        } else {
          cell += run;
          index += run.length - 1;
        }
      } else if (
        text.startsWith("[[", index) &&
        text.indexOf("]]", index + 2) !== -1
      ) {
        const end = text.indexOf("]]", index + 2);
        cell += text.slice(index, end + 2);
        index = end + 1;
      } else if (text[index] === "|") {
        cells.push(cell.trim());
        cell = "";
        separators++;
      } else cell += text[index];
    }
    cells.push(cell.trim());
    if (!separators) return null;
    if (text.startsWith("|")) cells.shift();
    if (text.endsWith("|") && cells.at(-1) === "") cells.pop();
    return cells;
  }
  function copyButton(text) {
    const node = element("button", "Copy");
    node.type = "button";
    node.className = "code-copy-btn";
    node.setAttribute("aria-label", "Copy code to clipboard");
    node.title = "Copy code";
    const show = (label, copied) => {
      node.textContent = label;
      if (copied) node.classList.add("copied");
      setTimeout(() => {
        node.textContent = "Copy";
        node.classList.remove("copied");
      }, 2000);
    };
    node.addEventListener("click", () => {
      if (typeof navigator === "undefined" || !navigator?.clipboard?.writeText)
        return show("Copied!", true);
      navigator.clipboard
        .writeText(text)
        .then(() => show("Copied!", true))
        .catch(() => show("Error", false));
    });
    return node;
  }
  function codeBlock(text) {
    const container = element("div");
    container.className = "code-block";
    const pre = element("pre");
    pre.append(element("code", text));
    container.append(pre, copyButton(text));
    return container;
  }
  // Append blank-separated paragraphs from a quote or alert body.
  function appendParagraphs(lines, target, context) {
    const paragraphs = lines
      .map((line) => (line.trim() ? line : ""))
      .join("\n")
      .split(/\n{2,}/)
      .map((text) => text.replace(/^\n+|\n+$/g, ""))
      .filter(Boolean);
    for (const text of paragraphs) {
      const node = element("p");
      context.inline(text, node);
      target.append(node);
    }
  }
  const ALERT_TITLES = {
    note: "Note",
    tip: "Tip",
    important: "Important",
    warning: "Warning",
    caution: "Caution",
  };
  function renderAlert(match, body, context) {
    const kind = match[1].toLowerCase();
    let title = match[2]?.trim() || ALERT_TITLES[kind];
    if (match[2]?.trim() && !body.length) {
      body = [title];
      title = ALERT_TITLES[kind];
    }
    const node = element("div");
    node.className = "markdown-alert markdown-alert-" + kind;
    node.setAttribute("role", "region");
    node.setAttribute("aria-label", title);
    const heading = element("p");
    heading.className = "markdown-alert-title";
    const icon = element("span");
    icon.className = "markdown-alert-icon";
    icon.setAttribute("aria-hidden", "true");
    heading.append(icon, document.createTextNode(title));
    node.append(heading);
    appendParagraphs(body, node, context);
    return node;
  }
  function renderQuote(lines, context) {
    const alert = lines[0].match(
      /^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\](?:\s*(.*))?$/i,
    );
    if (alert) return renderAlert(alert, lines.slice(1), context);
    const node = element("blockquote");
    const filled = lines.filter((line) => line.trim());
    if (filled.length === 1) context.inline(filled[0], node);
    else appendParagraphs(lines, node, context);
    return node;
  }
  function columnAlignment(cell) {
    if (!cell.endsWith(":")) return "left";
    return cell.startsWith(":") ? "center" : "right";
  }
  // Return the divider cells when a table starts at `index`, or null.
  function tableDivider(context, index, end) {
    if (index + 1 >= end) return null;
    const headers = table_row(context.text(index));
    const divider = table_row(context.text(index + 1));
    return headers?.length &&
      divider?.length === headers.length &&
      divider.every((cell) => /^:?-{3,}:?$/.test(cell))
      ? divider
      : null;
  }
  // Append the table at `index` and return the index of its last line.
  function renderTable(context, index, end, divider, target) {
    const headers = table_row(context.text(index));
    const wrapper = element("div");
    wrapper.className = "markdown-table";
    const table = element("table"),
      head = element("thead"),
      body = element("tbody");
    const addRow = (cells, parent, tag) => {
      const row = element("tr");
      divider.forEach((cell, column) => {
        const node = element(tag);
        node.className = "align-" + columnAlignment(cell);
        if (tag === "th") node.scope = "col";
        context.inline(cells[column] || "", node);
        row.append(node);
      });
      parent.append(row);
    };
    addRow(headers, head, "th");
    let last = index + 1;
    while (last + 1 < end && context.entries[last + 1].kind === "text") {
      const next = context.text(last + 1);
      const cells = /^ {0,3}(#{1,6}\s|>)/.test(next) ? null : table_row(next);
      if (!cells) break;
      addRow(cells, body, "td");
      last++;
    }
    table.append(head, body);
    wrapper.append(table);
    target.append(wrapper);
    return last;
  }
  // Append the code block at `index` and return the index of its last line.
  function renderCode(context, index, end, target) {
    const { kind, base, indent } = context.entries[index];
    const columns = kind === "code" ? base + CODE_INDENT : indent;
    const body = [];
    if (kind === "code") index--;
    while (index + 1 < end && context.entries[index + 1].kind === "code")
      body.push(dedent(context.lines[++index], columns));
    if (kind === "fence" && index + 1 < end) index++;
    target.append(codeBlock(body.join("\n")));
    return index;
  }
  function taskCheckbox(context, index, checked) {
    const node = element("input");
    node.type = "checkbox";
    node.checked = checked;
    if (context.onTaskToggle)
      node.addEventListener("change", () =>
        context.onTaskToggle(index, node.checked),
      );
    else node.disabled = true;
    return node;
  }
  // Append the item at `index` to `list`; return the index of its last line.
  function renderItem(context, index, end, list) {
    const { depth, rest } = context.entries[index];
    let last = index;
    while (last + 1 < end) {
      const next = context.entries[last + 1];
      const isInside =
        next.kind === "blank" ||
        next.depth > depth ||
        (next.depth === depth && next.kind !== "item");
      if (!isInside) break;
      last++;
    }
    const node = element("li");
    let text = rest.replace(/^([-*+]|\d+[.)])\s+/, "");
    const task = text.match(/^\[([ xX])\]\s*(.*)$/);
    if (task) {
      node.className = "task-item";
      node.append(
        taskCheckbox(context, index, task[1] !== " "),
        document.createTextNode(" "),
      );
      text = task[2];
    }
    renderBlocks(context, index + 1, last + 1, node, text);
    list.append(node);
    return last;
  }
  function openList(rest, target) {
    const number = rest.match(/^\d+/)?.[0];
    const list = element(number === undefined ? "ul" : "ol");
    if (number !== undefined && Number(number) !== 1)
      list.start = Number(number);
    target.append(list);
    return list;
  }
  function renderHeading(match, context) {
    const node = element("h" + match[1].length);
    node.id = uniqueId(headingId(match[2]), context.headingIds);
    context.inline(match[2], node);
    return node;
  }
  function quotedText(context, index, end) {
    if (index >= end || context.entries[index].kind !== "text") return null;
    return context.text(index).match(/^ {0,3}> ?(.*)$/)?.[1] ?? null;
  }
  /*
   * Append a heading, rule, quote or table starting at `index` and return the
   * index of its last line, or -1 when the line is paragraph text.
   */
  function renderTextBlock(context, index, end, target) {
    const line = context.text(index);
    const divider = tableDivider(context, index, end);
    if (divider) return renderTable(context, index, end, divider, target);
    const heading = line.match(/^(#{1,6})\s+(.+)$/);
    if (heading) target.append(renderHeading(heading, context));
    else if (/^\s*---+\s*$/.test(line)) target.append(element("hr"));
    else {
      const quote = [];
      let text;
      while ((text = quotedText(context, index, end)) !== null) {
        quote.push(text);
        index++;
      }
      if (!quote.length) return -1;
      target.append(renderQuote(quote, context));
      return index - 1;
    }
    return index;
  }
  /*
   * Append the blocks in lines [start, end) to `target`. For a list item,
   * `itemText` is the text after its marker; it starts the first paragraph,
   * which is not wrapped in <p>.
   */
  function renderBlocks(context, start, end, target, itemText) {
    let paragraph = itemText === undefined ? [] : [itemText];
    let isItemText = itemText !== undefined;
    let list = null;
    const flush = () => {
      if (paragraph.length) {
        const node = isItemText ? target : element("p");
        context.inline(paragraph.join("\n"), node);
        if (node !== target) target.append(node);
      }
      paragraph = [];
      isItemText = false;
    };
    for (let index = start; index < end; index++) {
      const { kind, rest } = context.entries[index];
      if (kind === "blank") {
        flush();
      } else if (kind === "item") {
        flush();
        const tag = /^\d/.test(rest) ? "OL" : "UL";
        if (list?.tagName.toUpperCase() !== tag) list = openList(rest, target);
        index = renderItem(context, index, end, list);
      } else {
        list = null;
        const block = document.createDocumentFragment();
        const last =
          kind === "text"
            ? renderTextBlock(context, index, end, block)
            : renderCode(context, index, end, block);
        if (last < 0) {
          paragraph.push(context.text(index));
          continue;
        }
        flush();
        target.append(block);
        index = last;
      }
    }
    flush();
  }
  function render(text, page, pages, navigate, onTaskToggle) {
    const lines = text.split(/\r?\n/);
    const entries = scan(lines);
    const root = document.createDocumentFragment();
    renderBlocks(
      {
        lines,
        entries,
        onTaskToggle,
        headingIds: new Set(),
        text: (index) => dedent(lines[index], entries[index].base),
        inline: (value, target) =>
          inline(value, target, { page, pages, navigate }),
      },
      0,
      lines.length,
      root,
    );
    return root;
  }
  function headings(text) {
    if (typeof text !== "string") return [];
    const lines = text.split(/\r?\n/);
    const entries = scan(lines);
    const list = [],
      used = new Set();
    for (const [index, line] of lines.entries()) {
      const heading = dedent(line, entries[index].base).match(
        /^(#{1,6})\s+(.+)$/,
      );
      if (!heading || entries[index].kind !== "text") continue;
      const title = heading[2].trim();
      list.push({
        level: heading[1].length,
        text: title,
        line: index + 1,
        id: uniqueId(headingId(title), used),
      });
    }
    return list;
  }
  function statistics(text, page, frame) {
    let words = 0,
      characters = 0;
    for (const match of text.matchAll(
      /[\p{L}\p{N}][\p{L}\p{M}\p{N}]*(?:['’][\p{L}\p{M}\p{N}]+)*/gu,
    ))
      words++;
    for (const character of text) characters++;
    const targets = new Set();
    for (const link of frame.querySelectorAll("a")) {
      if (link.dataset.wikiPage && link.dataset.wikiPage !== page)
        targets.add(link.dataset.wikiPage);
    }
    let headingCount = 0;
    for (let level = 1; level <= 6; level++)
      headingCount += frame.querySelectorAll("h" + level).length;
    return {
      words,
      characters,
      readingMinutes: words ? Math.ceil(words / 200) : 0,
      headings: headingCount,
      outgoing: targets.size,
      images: frame.querySelectorAll("img").length,
    };
  }
  return {
    render,
    resolve,
    scan,
    headings,
    statistics,
    images,
    imageOptions,
  };
})();
