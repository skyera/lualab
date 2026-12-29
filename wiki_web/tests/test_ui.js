// Execute the actual editor handlers and Markdown renderer with controlled
// responses.
const { test } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
class Node {
  constructor(tag = "div", text = "") {
    this.tagName = tag.toUpperCase();
    this.textContent = text;
    this.children = [];
    this.handlers = {};
    this.value = "";
    this.hidden = false;
    this.dataset = {};
    this.className = "";
    this.open = false;
    const classes = new Set();
    this.classList = {
      toggle(name, value) {
        const enabled = value ?? !classes.has(name);
        if (enabled) classes.add(name);
        else classes.delete(name);
        return enabled;
      },
      add: (name) => classes.add(name),
      remove: (name) => classes.delete(name),
      contains: (name) => classes.has(name),
    };
  }
  append(...nodes) {
    this.children.push(...nodes);
  }
  contains(node) {
    return (
      this === node || this.children.some((child) => child.contains?.(node))
    );
  }
  replaceChildren(...nodes) {
    this.children = nodes;
    this.textContent = "";
  }
  addEventListener(name, run) {
    this.handlers[name] = run;
  }
  setAttribute(name, value) {
    this.attributes ||= {};
    this.attributes[name] = String(value);
  }
  getAttribute(name) {
    return this.attributes?.[name] ?? this[name] ?? null;
  }
  removeAttribute(name) {
    if (this.attributes) delete this.attributes[name];
    delete this[name];
  }
  focus() {
    this.focused = true;
  }
  select() {}
  setSelectionRange(start, end) {
    this.selectionStart = start;
    this.selectionEnd = end;
  }
  scrollIntoView() {}
  showModal() {
    this.open = true;
  }
  close() {
    this.open = false;
  }
  setRangeText(text, start, end) {
    this.value = this.value.slice(0, start) + text + this.value.slice(end);
    this.selectionStart = this.selectionEnd = start + text.length;
  }
  querySelectorAll(tag) {
    return this.children.flatMap((n) => [
      ...(n.tagName?.toLowerCase() === tag ? [n] : []),
      ...(n.querySelectorAll?.(tag) || []),
    ]);
  }
  querySelector() {
    return this.querySelectorAll("button")[0] || new Node("button");
  }
}
const texts = (node) =>
  [node.textContent, ...node.children.map(texts)].join("");
const deferred = () => {
  let resolve, reject;
  const promise = new Promise((yes, no) => {
    resolve = yes;
    reject = no;
  });
  return { promise, resolve, reject };
};
test("quick capture shortcut appends a task without navigating or changing an unrelated draft", async () => {
  const { context, state, get, events } = harness();
  state.dirty = true;
  get("editor").value = "Unrelated unsaved text";
  let prevented = false;
  events.keydown({
    ctrlKey: true,
    shiftKey: true,
    key: "J",
    preventDefault() {
      prevented = true;
    },
  });
  assert.equal(prevented, true);
  assert.equal(get("capture-dialog").open, true);
  const date = vm.runInContext("captureState.date", context);
  assert.match(get("capture-target").textContent, new RegExp(date));
  get("capture-kind").value = "task";
  get("capture-text").setRangeText("Remember ", 0, 0);
  get("capture-text").setRangeText("学习", 9, 9);
  let payload;
  context.api = async (route, body) => {
    if (route.startsWith("/api/page?")) {
      const error = new Error("Missing");
      error.status = 404;
      throw error;
    }
    assert.equal(route, "/api/capture");
    payload = body;
    return {
      id: `Journal/${date.slice(0, 4)}/${date.slice(5, 7)}/${date}`,
      revision: "saved",
      content: "- [ ] Remember 学习",
    };
  };
  await get("capture-text").handlers.keydown({
    ctrlKey: true,
    key: "Enter",
    preventDefault() {},
  });
  assert.equal(payload.text, "Remember 学习");
  assert.equal(payload.kind, "task");
  assert.equal(payload.revision, "");
  assert.equal(payload.date, date);
  assert.equal(state.page.id, "Home");
  assert.equal(get("editor").value, "Unrelated unsaved text");
  assert.equal(state.dirty, true);
  assert.equal(get("capture-text").value, "");
  assert.match(get("capture-status").textContent, /Added to/);
});
test("capture saves the open journal draft before appending and updates its editor revision", async () => {
  const { context, state, get } = harness();
  get("capture-open").handlers.click();
  const date = vm.runInContext("captureState.date", context);
  const id = `Journal/${date.slice(0, 4)}/${date.slice(5, 7)}/${date}`;
  state.page = { id, title: date, content: "Old", revision: "r1" };
  state.pages = [state.page];
  state.dirty = true;
  get("editor").value = "Draft";
  get("capture-text").value = "New note";
  get("capture-kind").value = "note";
  const routes = [];
  context.api = async (route, body) => {
    routes.push(route);
    if (route === "/api/page") {
      assert.equal(body.content, "Draft");
      return { id, revision: "r2", content: "Draft" };
    }
    assert.equal(body.revision, "r2");
    return { id, revision: "r3", content: "Draft\n\nNew note\n" };
  };
  await get("capture-form").handlers.submit({ preventDefault() {} });
  assert.deepEqual(routes, ["/api/page", "/api/capture"]);
  assert.equal(state.page.revision, "r3");
  assert.equal(get("editor").value, "Draft\n\nNew note\n");
  assert.equal(state.dirty, false);
  assert.equal(get("editor").readOnly, false);
  state.blocked = true;
  get("capture-text").value = "Keep this";
  await get("capture-form").handlers.submit({ preventDefault() {} });
  assert.equal(routes.length, 2);
  assert.equal(get("capture-text").value, "Keep this");
  assert.match(get("capture-error").textContent, /draft first/);
});
test("capture failures retain input, cancel retains it, and empty input never submits", async () => {
  const { context, get, events } = harness();
  let calls = 0;
  get("capture-open").handlers.click();
  context.api = async () => {
    calls++;
    throw new Error("Read failed");
  };
  get("capture-text").value = "  \n";
  await get("capture-form").handlers.submit({ preventDefault() {} });
  assert.equal(calls, 0);
  assert.match(get("capture-error").textContent, /Enter a thought/);
  get("capture-text").value = "Keep <script> literal";
  get("capture-kind").value = "note";
  await get("capture-form").handlers.submit({ preventDefault() {} });
  assert.equal(calls, 1);
  assert.match(get("capture-error").textContent, /Read failed/);
  assert.equal(get("capture-text").value, "Keep <script> literal");
  context.api = async (route) => {
    if (route.startsWith("/api/page?")) return { revision: "r1" };
    const error = new Error("Journal changed");
    error.status = 409;
    throw error;
  };
  await get("capture-form").handlers.submit({ preventDefault() {} });
  assert.match(get("capture-error").textContent, /Journal changed/);
  get("capture-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(get("capture-dialog").open, false);
  get("capture-open").handlers.click();
  assert.equal(get("capture-text").value, "Keep <script> literal");
  let warned = false;
  events.beforeunload({
    preventDefault() {
      warned = true;
    },
  });
  assert.equal(warned, true);
});
test("capture blocks duplicate submits and dismissal during save, then distinguishes uncertain saves", async () => {
  const { context, get, events } = harness();
  const pending = deferred();
  let writes = 0;
  get("capture-open").handlers.click();
  get("capture-text").value = "Capture";
  get("capture-kind").value = "note";
  context.api = async (route) => {
    if (route.startsWith("/api/page?")) return { revision: "r1" };
    writes++;
    return pending.promise;
  };
  const saving = get("capture-form").handlers.submit({ preventDefault() {} });
  await Promise.resolve();
  await Promise.resolve();
  await get("capture-text").handlers.keydown({
    metaKey: true,
    key: "Enter",
    preventDefault() {},
  });
  get("capture-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(writes, 1);
  assert.equal(get("capture-dialog").open, true);
  events.keydown({ ctrlKey: true, key: "p", preventDefault() {} });
  assert.equal(get("switcher-dialog").open, false);
  pending.reject(new Error("Connection lost"));
  await saving;
  assert.equal(get("capture-text").value, "Capture");
  assert.match(get("capture-error").textContent, /may have completed/);
  assert.equal(get("capture-save").disabled, false);
  context.api = async (route) =>
    route.startsWith("/api/page?")
      ? { revision: "r1" }
      : { id: "Journal/test", revision: "r2" };
  context.refresh = async () => {
    throw new Error("Scan failed");
  };
  await get("capture-form").handlers.submit({ preventDefault() {} });
  assert.equal(get("capture-text").value, "");
  assert.match(get("capture-status").textContent, /Added/);
  assert.match(get("capture-error").textContent, /Capture saved.*Scan failed/);
});
test("capture shortcut respects existing dialogs and IME composition", () => {
  const { get, events } = harness();
  get("tasks-dialog").open = true;
  events.keydown({
    ctrlKey: true,
    shiftKey: true,
    key: "J",
    preventDefault() {},
  });
  assert.equal(get("capture-dialog").open, false);
  get("tasks-dialog").open = false;
  events.keydown({
    ctrlKey: true,
    shiftKey: true,
    isComposing: true,
    key: "J",
    preventDefault() {},
  });
  assert.equal(get("capture-dialog").open, false);
  get("capture-open").handlers.click();
  assert.equal(get("capture-dialog").open, true);
  get("tasks-open").handlers.click();
  assert.equal(get("tasks-dialog").open, false);
  get("export-open").handlers.click();
  assert.equal(get("export-dialog").open, false);
  get("switcher-open").handlers.click();
  assert.equal(get("switcher-dialog").open, false);
});
test("capture conflict on the open journal blocks its editor and keeps both drafts", async () => {
  const { context, state, get } = harness();
  get("capture-open").handlers.click();
  const date = vm.runInContext("captureState.date", context);
  state.page.id = `Journal/${date.slice(0, 4)}/${date.slice(5, 7)}/${date}`;
  get("capture-text").value = "New thought";
  get("capture-kind").value = "note";
  context.api = async () => {
    const error = new Error("Journal changed");
    error.status = 409;
    throw error;
  };
  await get("capture-form").handlers.submit({ preventDefault() {} });
  assert.equal(state.blocked, true);
  assert.equal(get("conflict").hidden, false);
  assert.equal(get("editor").value, "Initial");
  assert.equal(get("capture-text").value, "New thought");
  assert.match(get("message").textContent, /Close Capture/);
});
test("task dashboard filters, safely renders long text and paginates without losing filters", async () => {
  const { context, get } = harness();
  const today = vm.runInContext("dateKey(new Date())", context);
  const rows = [
    {
      id: "Work/学习",
      line: 2,
      text: "<img onerror=bad> " + "长".repeat(500),
      due: today,
      done: false,
      tags: ["work"],
    },
    {
      id: "Home",
      line: 3,
      text: "Later",
      due: "9999-01-01",
      done: true,
      tags: [],
    },
    {
      id: "Work/Old",
      line: 1,
      text: "Overdue",
      due: "2000-01-01",
      done: false,
      tags: ["work"],
    },
    ...Array.from({ length: 105 }, (_, i) => ({
      id: "Notes/" + i,
      line: 1,
      text: "No date",
      due: "",
      done: false,
      tags: [],
    })),
  ];
  context.api = async () => ({ tasks: rows });
  get("tasks-state").value = "open";
  await get("tasks-open").handlers.click();
  assert.equal(get("tasks-dialog").open, true);
  assert.equal(get("tasks-results").children.length, 100);
  await get("tasks-more").handlers.click();
  assert.equal(get("tasks-results").children.length, 107);
  get("tasks-folder").value = "Work";
  get("tasks-tag").value = "work";
  get("tasks-due").value = "today";
  get("tasks-due").handlers.change();
  assert.equal(get("tasks-results").children.length, 1);
  assert.match(texts(get("tasks-results")), /<img onerror=bad>/);
  assert.equal(get("tasks-results").querySelectorAll("img").length, 0);
  get("tasks-query").value = "missing";
  get("tasks-query").handlers.input();
  assert.match(get("tasks-status").textContent, /No matching/);
  get("tasks-query").value = "";
  get("tasks-due").value = "overdue";
  get("tasks-due").handlers.change();
  assert.match(texts(get("tasks-results")), /Overdue/);
  get("tasks-folder").value = "";
  get("tasks-tag").value = "";
  get("tasks-state").value = "done";
  get("tasks-due").value = "upcoming";
  get("tasks-state").handlers.change();
  assert.match(texts(get("tasks-results")), /Later/);
  get("tasks-state").value = "open";
  get("tasks-due").value = "none";
  get("tasks-due").handlers.change();
  assert.equal(get("tasks-results").children.length, 100);
});
test("task loading errors and stale responses preserve filters and allow retry", async () => {
  const { context, get } = harness();
  const pending = deferred();
  context.api = () => pending.promise;
  const loading = get("tasks-open").handlers.click();
  await Promise.resolve();
  await Promise.resolve();
  get("tasks-query").value = "keep";
  get("tasks-dialog").handlers.cancel({ preventDefault() {} });
  pending.resolve({
    tasks: [{ id: "Stale", line: 1, text: "Old", done: false }],
  });
  await loading;
  assert.equal(get("tasks-dialog").open, false);
  assert.equal(vm.runInContext("taskState.items.length", context), 0);
  context.api = async () => {
    throw new Error("disk unreadable");
  };
  await get("tasks-open").handlers.click();
  assert.match(get("tasks-error").textContent, /disk unreadable/);
  assert.equal(get("tasks-query").value, "keep");
  context.api = async () => ({ tasks: [] });
  await get("tasks-refresh").handlers.click();
  assert.equal(get("tasks-error").textContent, "");
  assert.match(get("tasks-status").textContent, /No matching/);
});
test("task checkboxes preserve failed edits and synchronize successful saves with the editor", async () => {
  const { context, state, get } = harness();
  const row = {
    id: "Home",
    line: 1,
    text: "Same",
    done: false,
    revision: "r1",
    tags: [],
    due: "",
  };
  context.api = async () => ({ tasks: [row] });
  get("tasks-state").value = "all";
  await get("tasks-open").handlers.click();
  context.api = async () => {
    throw new Error("Task page changed. Refresh the task list.");
  };
  let check = get("tasks-results").querySelectorAll("input")[0];
  check.checked = true;
  await check.handlers.change();
  assert.equal(row.done, false);
  assert.equal(get("editor").value, "Initial");
  assert.match(get("tasks-error").textContent, /changed/);
  let payload;
  context.api = async (route, body) => {
    payload = body;
    return { id: "Home", revision: "r3", content: "- [x] Same" };
  };
  check = get("tasks-results").querySelectorAll("input")[0];
  check.checked = true;
  await check.handlers.change();
  assert.equal(payload.revision, "r1");
  assert.equal(payload.line, 1);
  assert.equal(payload.done, true);
  assert.equal(state.page.revision, "r3");
  assert.equal(get("editor").value, "- [x] Same");
  assert.equal(row.done, true);
  assert.equal(state.loading, false);
  state.blocked = true;
  get("editor").value = "Unsaved draft";
  check = get("tasks-results").querySelectorAll("input")[0];
  check.checked = false;
  await check.handlers.change();
  assert.equal(get("editor").value, "Unsaved draft");
  assert.equal(row.done, true);
  assert.match(get("tasks-error").textContent, /draft/);
});
test("task source navigation selects the correct Unicode line and keeps failures visible", async () => {
  const { context, get } = harness();
  const row = {
    id: "Home",
    line: 2,
    text: "学习",
    done: false,
    revision: "r1",
    tags: [],
    due: "",
  };
  context.api = async (route) =>
    route === "/api/tasks"
      ? { tasks: [row] }
      : {
          id: "Home",
          title: "Home",
          revision: "r1",
          content: "# 中文\n- [ ] 学习\n",
        };
  await get("tasks-open").handlers.click();
  await get("tasks-results").querySelectorAll("button")[0].handlers.click();
  assert.equal(get("tasks-dialog").open, false);
  assert.equal(get("editor").selectionStart, "# 中文\n".length);
  assert.equal(get("editor").selectionEnd, "# 中文\n- [ ] 学习".length);
  await get("tasks-open").handlers.click();
  context.api = async () => {
    throw new Error("Page unreadable");
  };
  await get("tasks-results").querySelectorAll("button")[0].handlers.click();
  assert.equal(get("tasks-dialog").open, true);
  assert.match(get("tasks-error").textContent, /Could not open/);
});
test("pending task saves block repeated changes, close and global shortcuts", async () => {
  const { context, get, events } = harness();
  const row = {
    id: "Other",
    line: 1,
    text: "Task",
    revision: "r2",
    done: false,
  };
  context.api = async () => ({ tasks: [row] });
  await get("tasks-open").handlers.click();
  const pending = deferred();
  let calls = 0;
  context.api = () => {
    calls++;
    return pending.promise;
  };
  const check = get("tasks-results").querySelectorAll("input")[0];
  check.checked = true;
  const saving = check.handlers.change();
  await Promise.resolve();
  await Promise.resolve();
  get("tasks-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(get("tasks-dialog").open, true);
  assert.equal(get("tasks-close").disabled, true);
  await check.handlers.change();
  assert.equal(calls, 1);
  await events.keydown({ ctrlKey: true, key: "p", preventDefault() {} });
  assert.equal(get("switcher-dialog").open, false);
  pending.resolve({ id: "Other", revision: "r3", content: "- [x] Task" });
  await saving;
  assert.equal(get("tasks-close").disabled, false);
  get("tasks-close").handlers.click();
  assert.equal(get("tasks-dialog").open, false);
});
test("export generator rejects empty scopes, changed revisions, missing files and oversized content", async () => {
  const { context } = harness();
  vm.runInContext(
    fs.readFileSync(path.join(__dirname, "../static/export.js"), "utf8"),
    context,
  );
  const exporter = vm.runInContext("WikiExport", context);
  const controller = new AbortController();
  await assert.rejects(
    exporter.generate("invalid", "Home", controller.signal),
    /valid export scope/,
  );
  context.fetch = async () => ({ ok: true, json: async () => ({ pages: [] }) });
  await assert.rejects(
    exporter.generate("notebook", "", controller.signal),
    /no saved pages/,
  );
  const row = { id: "Home", revision: "expected" };
  context.fetch = async (route) => ({
    ok: true,
    json: async () =>
      route === "/api/state"
        ? { pages: [row] }
        : { id: "Home", revision: "changed", content: "Text" },
  });
  await assert.rejects(
    exporter.generate("page", "Home", controller.signal),
    /changed during export/,
  );
  context.fetch = async (route) =>
    route === "/api/state"
      ? { ok: true, json: async () => ({ pages: [row] }) }
      : { ok: false, json: async () => ({ error: "Page missing" }) };
  await assert.rejects(
    exporter.generate("page", "Home", controller.signal),
    /Page missing/,
  );
  context.fetch = async (route) => ({
    ok: true,
    json: async () =>
      route === "/api/state"
        ? { pages: [row] }
        : {
            id: "Home",
            revision: "expected",
            content: "x".repeat(64 * 1024 * 1024 + 1),
          },
  });
  await assert.rejects(
    exporter.generate("page", "Home", controller.signal),
    /64 MiB/,
  );
});
test("whole-notebook export refuses to omit unreadable pages", async () => {
  const { context } = harness();
  context.fetch = async () => ({
    ok: true,
    json: async () => ({
      pages: [{ id: "Home", revision: "one" }],
      problems: [{ file: "Bad.md", error: "Not UTF-8" }],
    }),
  });
  vm.runInContext(
    fs.readFileSync(path.join(__dirname, "../static/export.js"), "utf8"),
    context,
  );
  const exporter = vm.runInContext("WikiExport", context);
  const { signal } = new AbortController();
  await assert.rejects(
    exporter.generate("notebook", "", signal),
    /cannot read Bad\.md/,
  );
  // A single page gets past the check and stops at the stubbed page data.
  await assert.rejects(
    exporter.generate("page", "Home", signal),
    /changed during export/,
  );
});
test("unreadable pages are listed in a warning that clears", async () => {
  const { context, get, refresh } = harness();
  const refreshWith = async (problems) => {
    context.api = async () => ({
      pages: [],
      trash: [],
      data_dir: "/notes",
      problems,
    });
    await refresh();
    return get("page-problems");
  };
  const bad = { file: "Bad.md", error: "Not UTF-8" };
  let warning = await refreshWith([bad]);
  assert.equal(warning.hidden, false);
  assert.match(warning.textContent, /1 item could not/);
  assert.match(warning.textContent, /Bad\.md: Not UTF-8/);
  warning = await refreshWith([bad, { file: "Two.md", error: "Too big" }]);
  assert.match(warning.textContent, /2 items could not/);
  warning = await refreshWith([]);
  assert.equal(warning.hidden, true);
  assert.equal(warning.textContent, "");
});
test("pages with non-portable names are listed for renaming", () => {
  const { context, get } = harness();
  const warning = get("page-problems");
  context.renderProblems([], ["Plan?", "Sub/CON"]);
  assert.equal(warning.hidden, false);
  assert.match(warning.textContent, /Rename these pages.*Plan\?\nSub\/CON$/s);
  assert.doesNotMatch(warning.textContent, /could not be read/);
  context.renderProblems([{ file: "Bad.md", error: "Not UTF-8" }], ["Plan?"]);
  assert.match(warning.textContent, /Bad\.md: Not UTF-8.*Plan\?$/s);
  context.renderProblems([], []);
  assert.equal(warning.hidden, true);
});
test("HTML export uses saved content, downloads the requested scope and restores editor state", async () => {
  const { context, state, get } = harness();
  let args, downloaded;
  context.WikiExport = {
    generate: async (...values) => {
      args = values;
      return "<!doctype html>";
    },
    download: (...values) => {
      downloaded = values;
    },
  };
  get("export-open").handlers.click();
  assert.equal(get("export-scope").value, "page");
  await get("export-start").handlers.click();
  assert.equal(args[0], "page");
  assert.equal(args[1], "Home");
  assert.equal(downloaded[1], "Home.html");
  assert.equal(get("editor").readOnly, false);
  assert.equal(state.loading, false);
  get("export-scope").value = "notebook";
  await get("export-start").handlers.click();
  assert.equal(downloaded[1], "LeafWiki.html");
});

test("export cancellation, failures and unsaved conflicts never download partial data", async () => {
  const { context, state, get } = harness();
  let downloads = 0;
  const pending = deferred();
  context.WikiExport = {
    generate: () => pending.promise,
    download() {
      downloads++;
    },
  };
  get("export-open").handlers.click();
  const running = get("export-start").handlers.click();
  await Promise.resolve();
  await Promise.resolve();
  get("export-cancel").handlers.click();
  pending.resolve("Partial");
  await running;
  assert.equal(downloads, 0);
  assert.equal(get("export-dialog").open, false);
  assert.equal(get("editor").readOnly, false);
  assert.equal(state.loading, false);
  get("export-open").handlers.click();
  context.WikiExport.generate = async () => {
    throw new Error("A page changed during export");
  };
  await get("export-start").handlers.click();
  assert.match(get("export-status").textContent, /page changed/);
  state.dirty = true;
  get("editor").value = "Draft";
  context.api = async () => {
    throw new Error("Conflict");
  };
  await get("export-start").handlers.click();
  assert.equal(downloads, 0);
  assert.equal(get("editor").value, "Draft");
});
// Describe rendered nodes as nested tags, e.g. "ul(li(a ul(li(b))))".
function outline(node) {
  const inner = node.children.map(outline).filter(Boolean).join(" ");
  const tag = node.tagName.toLowerCase();
  const text = (node.textContent || "").trim();
  if (tag === "#text") return text;
  const body = [text, inner].filter(Boolean).join(" ");
  if (tag === "fragment") return body;
  if (tag === "button") return "";
  return tag + (node.start ? "@" + node.start : "") + "(" + body + ")";
}
const renderOutline = (markdown, text) =>
  outline(markdown.render(text, "Home", new Set(["Home"]), () => {}));
test("the line scanner matches the shared fixture", () => {
  const { markdown } = harness();
  const cases = JSON.parse(
    fs.readFileSync(path.join(__dirname, "line_cases.json"), "utf8"),
  );
  assert.ok(cases.length > 10);
  for (const { name, text, kinds } of cases) {
    const actual = markdown
      .scan(text.split("\n"))
      .map(({ kind }) => (kind === "fence" ? "code" : kind));
    assert.equal(actual.join(" "), kinds, name);
  }
});
test("lists nest, continue across blank lines and hold other blocks", () => {
  const { markdown } = harness();
  for (const [text, expected] of [
    ["- a\n    - b\n- c", "ul(li(a ul(li(b))) li(c))"],
    ["- a\n  1. b\n  2. c", "ul(li(a ol(li(b) li(c))))"],
    ["1. a\n\n2. b\n\n3. c", "ol(li(a) li(b) li(c))"],
    ["3. a\n4. b", "ol@3(li(a) li(b))"],
    ["- a\n  more\n\n  next", "ul(li(a\nmore p(next)))"],
    ["- a\n\ntext\n\n- b", "ul(li(a)) p(text) ul(li(b))"],
    [
      "1. a\n\n    ```\n    x\n      y\n    ```\n2. b",
      "ol(li(a div(pre(code(x\n  y)))) li(b))",
    ],
    ["- a\n\n      code\n- b", "ul(li(a div(pre(code(code)))) li(b))"],
    ["- a\n  > q", "ul(li(a blockquote(q)))"],
    ["p\n\n    code\n\tmore", "p(p) div(pre(code(code\nmore)))"],
    ["```\n- a\n```\n", "div(pre(code(- a)))"],
    ["```\n```\n# T", "div(pre(code())) h1(T)"],
    ["- a\n1. b", "ul(li(a)) ol(li(b))"],
  ]) {
    assert.equal(renderOutline(markdown, text), expected);
  }
});
test("heading ids are prefixed, unique and shared by outline and links", () => {
  const { markdown } = harness();
  const text =
    "# Backlinks\n## Notes\n## Notes\n## Notes 2\n- a\n\n  ## In list\n## 学习";
  const ids = [
    "heading-backlinks",
    "heading-notes",
    "heading-notes-2",
    "heading-notes-2-2",
    "heading-in-list",
    "heading-学习",
  ];
  const visited = [];
  const root = markdown.render(text, "Home", new Set(["Home"]), () => {});
  const rendered = ["h1", "h2"].flatMap((tag) => root.querySelectorAll(tag));
  assert.deepEqual(
    rendered.map((node) => node.id),
    ids,
  );
  assert.deepEqual(
    Array.from(markdown.headings(text), (item) => item.id),
    ids,
  );
  const links = markdown
    .render(
      "[[Home#My Heading]] [[Home#my-heading]] [[Home]]",
      "Home",
      new Set(["Home"]),
      (id, anchor) => visited.push(anchor),
    )
    .querySelectorAll("a");
  for (const link of links) link.handlers.click({ preventDefault() {} });
  assert.deepEqual(visited, ["heading-my-heading", "heading-my-heading", ""]);
});
test("failed saves retry with growing delays until one succeeds", async () => {
  const { context, state, get, timers, delays } = harness();
  let failures = 7,
    calls = 0;
  context.api = async () => {
    calls++;
    if (failures-- > 0) throw new Error("Server unreachable");
    return { revision: "r2", tags: [] };
  };
  const takeTimer = () => {
    assert.equal(timers.size, 1);
    const [[id, run]] = timers;
    timers.delete(id);
    return { run, delay: delays.get(id) };
  };
  state.dirty = true;
  get("editor").value = "Draft";
  assert.equal(await context.save(), false);
  assert.match(get("save-status").textContent, /Retrying in 2 s/);
  const waited = [];
  while (state.dirty) {
    const { run, delay } = takeTimer();
    waited.push(delay / 1000);
    await run();
  }
  assert.deepEqual(waited, [2, 4, 8, 16, 32, 60, 60]);
  assert.equal(calls, 8);
  assert.equal(get("save-status").textContent, "✓ Saved");
  assert.equal(get("message").textContent, "");
  assert.equal(timers.size, 0);
});
test("a save conflict is never retried", async () => {
  const { context, state, get, timers } = harness();
  context.api = async () => {
    throw Object.assign(new Error("Changed"), { status: 409 });
  };
  state.dirty = true;
  get("editor").value = "Draft";
  assert.equal(await context.save(), false);
  assert.equal(state.blocked, true);
  assert.equal(timers.size, 0);
});
test("Back and Forward follow visits and keep unsaved drafts", async () => {
  const { context, state, get, events } = harness();
  context.renderTree = context.renderOutline = () => {};
  let offline = false;
  context.api = async (route) => {
    if (offline) throw new Error("Offline");
    const id = decodeURIComponent(route.split("=")[1]);
    return { id, title: id, content: id, revision: "r", backlinks: [] };
  };
  const goTo = async (id) => {
    context.location.hash = "#page=" + id;
    await events.popstate();
  };
  await context.openPage("Home");
  assert.equal(context.history.visits, 0);
  await context.openPage("Other");
  assert.equal(context.history.visits, 1);
  assert.equal(context.location.hash, "#page=Other");
  await context.openPage("Other");
  assert.equal(context.history.visits, 1);
  await goTo("Home");
  assert.equal(state.page.id, "Home");
  assert.equal(context.history.visits, 1);
  await goTo("Gone");
  assert.equal(state.page.id, "Home");
  assert.match(get("message").textContent, /"Gone" no longer exists/);
  assert.equal(context.location.hash, "#page=Home");
  offline = true;
  state.dirty = true;
  get("editor").value = "Draft";
  await goTo("Other");
  assert.equal(state.page.id, "Home");
  assert.equal(get("editor").value, "Draft");
  assert.equal(context.location.hash, "#page=Home");
});
test("inline formatting nests and handles escapes, URLs and files", () => {
  const { markdown } = harness();
  const describe = (node) => {
    const inner =
      (node.textContent || "") + node.children.map(describe).join("");
    const tag = node.tagName.toLowerCase();
    if (tag === "#text" || tag === "fragment") return inner;
    const target = node.dataset.wikiPage || node.href;
    return "<" + tag + (target ? " " + target : "") + ">" + inner + "</>";
  };
  const render = (text) =>
    describe(markdown.render(text, "A/Home", new Set(["A/Home"]), () => {}));
  for (const [text, expected] of [
    ["**see [[B]]**", "<strong>see <a B>B</></>"],
    ["**a `b` *c* d**", "<strong>a <code>b</> <em>c</> d</>"],
    ["***both***", "<strong><em>both</></>"],
    ["*a **b** c*", "<em>a <strong>b</> c</>"],
    ["_a_ __b__ snake_case_name", "<em>a</> <strong>b</> snake_case_name"],
    ["2 * 3 * 4 and a ** b", "2 * 3 * 4 and a ** b"],
    [String.raw`\*a\* \[[B]] \\`, "*a* [[B]] \\"],
    [
      "see https://a.org/x_(y). ok",
      "see <a https://a.org/x_(y)>https://a.org/x_(y)</>. ok",
    ],
    ["(https://a.org/x)", "(<a https://a.org/x>https://a.org/x</>)"],
    ["[w](https://a.org/L_(l))", "<a https://a.org/L_(l)>w</>"],
    [
      "[https://a.org](https://a.org)",
      "<a https://a.org><span>https://a.org</></>",
    ],
    ["[x](B.md) [y](../C.md#t)", "<a A/B>x</> <a C>y</>"],
    ["[z](/D%20E.md)", "<a D E>z</>"],
    ["[n](x.txt) [j](javascript:a.md)", "<span>n</> <span>j</>"],
    ["~~a **b**~~", "<del>a <strong>b</></>"],
    ["`**x** https://a.org`", "<code>**x** https://a.org</>"],
  ])
    assert.equal(render(text), "<p>" + expected + "</>", text);
});
test("images inside formatting are found where they are rendered", () => {
  const { markdown } = harness();
  const text =
    "x **a ![i](Home.attachments/a.png)** \\![n](Home.attachments/b.png)";
  const found = markdown.images(text, "A/Home");
  assert.equal(found.length, 1);
  assert.equal(text.slice(found[0].start, found[0].end), found[0].base);
});
test("unclosed inline markers in long text stay fast", () => {
  const { markdown } = harness();
  for (const marker of "* ** _ __ ~~ [ [[ `a ![ (".split(" ")) {
    const started = Date.now();
    markdown.render((marker + "x ").repeat(4000), "A", new Set(), () => {});
    assert.ok(Date.now() - started < 2000, marker);
  }
});
test("nested task checkboxes report their own source line", () => {
  const { markdown } = harness();
  const toggled = [];
  const root = markdown.render(
    "- [ ] a\n    - [x] b\n\n- [ ] c",
    "Home",
    new Set(),
    () => {},
    (line, checked) => toggled.push([line, checked]),
  );
  const boxes = root.querySelectorAll("input");
  assert.deepEqual(
    boxes.map((box) => box.checked),
    [false, true, false],
  );
  for (const box of boxes) box.handlers.change();
  assert.deepEqual(toggled, [
    [0, false],
    [1, true],
    [3, false],
  ]);
});
test("tag filters group pages across folders and preserve search matches", () => {
  const { context, state, get } = harness();
  state.pages = [
    { id: "A/One", title: "One", tags: ["work", "学习"] },
    { id: "B/Two", title: "Two", tags: ["work"] },
    { id: "C/Other", title: "Other", tags: [] },
  ];
  context.renderTagFilter();
  context.renderTree();
  assert.match(texts(get("tag-filter")), /#work \(2\)/);
  get("tag-filter").value = "work";
  get("tag-filter").handlers.change();
  assert.equal(get("tree").querySelectorAll("button").length, 2);
  context.renderTree([state.pages[0]]);
  get("tag-filter").value = "学习";
  get("tag-filter").handlers.change();
  assert.equal(get("tree").querySelectorAll("button").length, 1);
  get("tag-filter").value = "missing";
  get("tag-filter").handlers.change();
  assert.match(texts(get("tree")), /No matching pages tagged/);
});
test("built-in templates preview and create Markdown through actual form handlers", async () => {
  const { context, get } = harness();
  const expected = {
    blank: "# 设计\n\n",
    study: "## Key ideas",
    meeting: "## Action items",
    journal: "## Highlights",
  };
  for (const [template, text] of Object.entries(expected)) {
    context.ask("create", "Projects/设计");
    get("page-template").value = template;
    await get("page-template").handlers.change();
    assert.ok(get("template-preview").textContent.includes(text));
    let saved;
    context.api = async (route, payload) => {
      saved = payload;
      return {};
    };
    context.openPage = async () => true;
    await get("prompt-form").handlers.submit({ preventDefault() {} });
    assert.equal(saved.id, "Projects/设计");
    assert.equal(saved.revision, "");
    assert.equal(saved.content, get("template-preview").textContent);
    assert.equal(get("prompt-dialog").open, false);
  }
  const expanded = context.templateText(
    "{{title}} {{path}} {{date}} {{weekday}} {{unknown}}",
    "Journal/2024/02/2024-02-29",
  );
  assert.equal(
    expanded,
    "2024-02-29 Journal/2024/02/2024-02-29 2024-02-29 Thursday {{unknown}}",
  );
  context.ask("rename", "Home");
  assert.equal(get("template-fields").hidden, true);
});

test("custom templates load safely, expand once and ignore stale responses", async () => {
  const { context, state, get } = harness();
  state.pages.push({ id: "Templates/学习", title: "学习" });
  context.ask("create", "Notes/$&{{date}}");
  assert.equal(get("page-template").children.length, 5);
  const pending = deferred();
  context.api = () => pending.promise;
  get("page-template").value = "page:Templates/学习";
  const loading = get("page-template").handlers.change();
  assert.match(get("template-preview").textContent, /Loading/);
  await get("prompt-form").handlers.submit({ preventDefault() {} });
  assert.match(get("prompt-error").textContent, /finish loading/);
  get("page-template").value = "study";
  await get("page-template").handlers.change();
  pending.resolve({ content: "Stale template" });
  await loading;
  assert.match(get("template-preview").textContent, /Key ideas/);
  context.api = async () => ({
    content: "# {{title}}\n{{path}}\n<script>unsafe</script>\n{{date}}",
  });
  get("page-template").value = "page:Templates/学习";
  await get("page-template").handlers.change();
  assert.match(get("template-preview").textContent, /# \$&\{\{date\}\}/);
  assert.equal(get("template-preview").children.length, 0);
  get("prompt-value").value = "New/Name";
  get("prompt-value").handlers.input();
  assert.match(get("template-preview").textContent, /# Name\nNew\/Name/);
});

test("template load failures and creation conflicts preserve the dialog and never overwrite a page", async () => {
  const { context, state, get } = harness();
  state.pages.push({ id: "Templates/Bad", title: "Bad" });
  context.ask("create", "Home");
  context.api = async () => {
    throw new Error("Template missing");
  };
  get("page-template").value = "page:Templates/Bad";
  await get("page-template").handlers.change();
  assert.match(get("prompt-error").textContent, /missing/);
  let calls = 0;
  context.api = async () => {
    calls++;
    return {};
  };
  await get("prompt-form").handlers.submit({ preventDefault() {} });
  assert.equal(calls, 0);
  get("page-template").value = "blank";
  await get("page-template").handlers.change();
  context.api = async (route, payload) => {
    assert.equal(payload.revision, "");
    throw new Error("This page already exists");
  };
  await get("prompt-form").handlers.submit({ preventDefault() {} });
  assert.equal(get("prompt-dialog").open, true);
  assert.match(get("prompt-error").textContent, /already exists/);
  assert.equal(get("editor").value, "Initial");
  assert.equal(get("page-template").disabled, false);
});
test("page switcher filters locally, ranks names and handles keyboard boundary tokens", async () => {
  const { context, state, get, events } = harness();
  state.pages = [
    state.page,
    { id: "Projects/Design", title: "Design" },
    { id: "Notes/Design ideas", title: "Design ideas" },
    { id: "学习/笔记", title: "笔记" },
  ];
  context.document.activeElement = get("editor");
  context.api = async () => {
    throw new Error("Typing must not request the network");
  };
  let prevented = false;
  events.keydown({
    ctrlKey: true,
    key: "p",
    preventDefault() {
      prevented = true;
    },
  });
  assert.equal(prevented, true);
  assert.equal(get("switcher-dialog").open, true);
  get("switcher-query").value = "design";
  get("switcher-query").handlers.input();
  assert.equal(get("switcher-results").children.length, 2);
  assert.match(
    texts(get("switcher-results").children[0]),
    /Projects \/ Design/,
  );
  const key = (value) =>
    get("switcher-query").handlers.keydown({ key: value, preventDefault() {} });
  key("ArrowUp");
  assert.equal(
    get("switcher-results").children[0].classList.contains("selected"),
    true,
  );
  key("ArrowDown");
  key("ArrowDown");
  assert.equal(
    get("switcher-results").children[1].classList.contains("selected"),
    true,
  );
  let opened;
  context.openPage = async (id) => {
    opened = id;
    return true;
  };
  await key("Enter");
  assert.equal(opened, "Notes/Design ideas");
  assert.equal(get("switcher-dialog").open, false);
  get("switcher-open").handlers.click();
  get("switcher-query").value = "学习:笔记";
  get("switcher-query").handlers.input();
  assert.equal(get("switcher-results").children.length, 1);
  key("Escape");
  assert.equal(get("switcher-dialog").open, false);
  assert.equal(get("editor").focused, true);
});

test("page switcher renders empty, long and hostile names and preserves unsaved drafts on failure", async () => {
  const { context, state, get } = harness();
  state.pages = [];
  get("switcher-open").handlers.click();
  assert.match(get("switcher-status").textContent, /No pages yet/);
  await get("switcher-query").handlers.keydown({
    key: "Enter",
    preventDefault() {},
  });
  state.pages = Array.from({ length: 80 }, (_, i) => ({
    id: "Folder/Page" + i,
    title: "Page" + i,
  }));
  state.pages.push({
    id: "学习/<img src=x>/" + "x".repeat(150),
    title: "<img src=x>",
  });
  context.renderSwitcher();
  assert.equal(get("switcher-results").children.length, 50);
  assert.match(get("switcher-status").textContent, /50 of 81/);
  get("switcher-query").value = "<img";
  get("switcher-query").handlers.input();
  assert.equal(get("switcher-results").querySelectorAll("img").length, 0);
  assert.match(texts(get("switcher-results")), /<img src=x>/);
  get("switcher-query").value = "missing";
  get("switcher-query").handlers.input();
  assert.match(get("switcher-status").textContent, /No matching/);
  get("switcher-query").value = "Page1";
  get("switcher-query").handlers.input();
  state.dirty = true;
  get("editor").value = "Unsaved draft";
  context.api = async () => {
    throw new Error("Injected save failure");
  };
  await get("switcher-results").children[0].handlers.click();
  assert.equal(get("switcher-dialog").open, true);
  assert.equal(get("editor").value, "Unsaved draft");
  assert.equal(state.page.id, "Home");
  assert.equal(state.dirty, true);
  assert.match(get("switcher-status").textContent, /save failure/);
  assert.equal(get("switcher-query").disabled, false);
});

test("page switcher preserves selection on refresh, avoids other modals and ignores IME Enter", async () => {
  const { context, get, events } = harness();
  get("history-dialog").open = true;
  get("switcher-open").handlers.click();
  assert.equal(get("switcher-dialog").open, false);
  get("history-dialog").open = false;
  events.keydown({ metaKey: true, key: "p", preventDefault() {} });
  get("switcher-query").handlers.keydown({
    key: "ArrowDown",
    preventDefault() {},
  });
  context.renderSwitcher(true);
  assert.equal(
    get("switcher-results").children[1].classList.contains("selected"),
    true,
  );
  let calls = 0;
  context.openPage = async () => {
    calls++;
    return true;
  };
  await get("switcher-query").handlers.keydown({
    key: "Enter",
    isComposing: true,
    preventDefault() {},
  });
  assert.equal(calls, 0);
  get("switcher-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(get("switcher-dialog").open, false);
});
test("history lists empty and populated versions, previews safe text and restores through handlers", async () => {
  const { context, state, get } = harness();
  const old = "a".repeat(64);
  let payload;
  context.api = async (route, data) => {
    if (route.startsWith("/api/history?"))
      return { current_revision: "r1", versions: [] };
    throw new Error("Unexpected route");
  };
  await get("page-history").handlers.click();
  assert.match(get("history-status").textContent, /No earlier versions/);
  get("history-close").handlers.click();
  context.api = async (route, data) => {
    if (route.startsWith("/api/history?"))
      return {
        current_revision: "r1",
        versions: [{ revision: old, saved_at: 1, bytes: 100 }],
      };
    if (route.startsWith("/api/version?"))
      return { revision: old, content: "<script>学习</script>" };
    if (route === "/api/history/restore") {
      payload = data;
      return { revision: old, content: "<script>学习</script>" };
    }
    throw new Error("Unexpected route");
  };
  await get("page-history").handlers.click();
  await get("history-list").children[0].handlers.click();
  assert.equal(get("history-preview").textContent, "<script>学习</script>");
  assert.equal(get("history-preview").children.length, 0);
  await get("history-restore").handlers.click();
  assert.equal(payload.selected, old);
  assert.equal(payload.revision, "r1");
  assert.equal(get("editor").value, "<script>学习</script>");
  assert.equal(state.dirty, false);
  assert.equal(get("editor").readOnly, false);
  assert.equal(get("history-dialog").open, false);
});

test("line comparison covers edits, empty text and large rewrites", () => {
  const { context } = harness();
  const { compare, collapse } = vm.runInContext("WikiDiff", context);
  const show = (before, after) => {
    const marks = { added: "+", removed: "-", same: " " };
    return compare(before, after)
      .rows.map((row) => marks[row.kind] + row.text)
      .join("|");
  };
  assert.equal(show("a\nb\nc", "a\nB\nc"), " a|-b|+B| c");
  assert.equal(show("a\nb\nc\nd", "b\nc\nx\nd"), "-a| b| c|+x| d");
  assert.equal(show("", "学习 🌿"), "+学习 🌿");
  assert.equal(show("a", ""), "-a");
  assert.equal(show("", ""), "");
  assert.equal(show("a\r\nb", "a\nb"), " a| b");
  const long = "x".repeat(100000);
  assert.equal(compare(long, long + "y").added, 1);
  const lines = (prefix) =>
    Array.from({ length: 20000 }, (_, i) => prefix + i).join("\n");
  const rewrite = compare(lines("a"), lines("b"));
  assert.equal(rewrite.isExact, false);
  assert.equal(rewrite.added, 20000);
  const one = compare(lines("a"), lines("a").replace("a500\n", "new\n"));
  const collapsed = collapse(one.rows);
  assert.equal(collapsed.length, 10);
  assert.equal(collapsed[0].count, 497);
  assert.equal(collapsed.at(-1).count, 20000 - 497 - 7);
});
test("history shows changes since a version or its full text", async () => {
  const { context, get } = harness();
  get("editor").value = "Title\nNew <b>\nEnd";
  const versions = [{ revision: "old", saved_at: 1, bytes: 9 }];
  context.api = async (route) =>
    route.startsWith("/api/history?")
      ? { current_revision: "r1", versions }
      : { revision: "old", content: "Title\nOld\nEnd" };
  get("history-changes").checked = true;
  await get("page-history").handlers.click();
  await get("history-list").children[0].handlers.click();
  const preview = get("history-preview");
  assert.deepEqual(
    [...preview.children].map((node) => node.textContent),
    ["  Title", "- Old", "+ New <b>", "  End"],
  );
  assert.match(get("history-summary").textContent, /\+1 added, −1 removed/);
  get("history-changes").checked = false;
  get("history-changes").handlers.change();
  assert.equal(preview.textContent, "Title\nOld\nEnd");
  assert.equal(get("history-summary").textContent, "");
  get("history-close").handlers.click();
});
test("history ignores stale previews and closed-dialog responses; restore conflicts keep the current text", async () => {
  const { context, state, get } = harness();
  const first = deferred(),
    second = deferred();
  let calls = 0;
  context.api = async (route) =>
    route.startsWith("/api/history?")
      ? {
          current_revision: "r1",
          versions: [
            { revision: "a", saved_at: 1, bytes: 0 },
            { revision: "b", saved_at: 2, bytes: 999999 },
          ],
        }
      : ++calls === 1
        ? first.promise
        : second.promise;
  await get("page-history").handlers.click();
  const one = get("history-list").children[0].handlers.click();
  const two = get("history-list").children[1].handlers.click();
  second.resolve({ revision: "b", content: "Newest preview" });
  await two;
  first.resolve({ revision: "a", content: "Stale" });
  await one;
  assert.equal(get("history-preview").textContent, "Newest preview");
  context.api = async () => {
    throw new Error("Page changed. Reload history before restoring.");
  };
  await get("history-restore").handlers.click();
  assert.match(get("history-status").textContent, /Page changed/);
  assert.equal(get("editor").value, "Initial");
  assert.equal(state.page.revision, "r1");
  assert.equal(get("editor").readOnly, false);
  const pending = deferred();
  context.api = () => pending.promise;
  const opening = get("page-history").handlers.click();
  await Promise.resolve();
  await Promise.resolve();
  get("history-dialog").handlers.cancel({ preventDefault() {} });
  pending.resolve({
    current_revision: "r1",
    versions: [{ revision: "late", saved_at: 1, bytes: 1 }],
  });
  await opening;
  assert.equal(get("history-dialog").open, false);
  assert.equal(get("history-list").children.length, 0);
});

test("history detects edits made before opening and protects drafts when saving fails", async () => {
  const { context, state, get } = harness();
  const old = "a".repeat(64);
  context.api = async (route) =>
    route.startsWith("/api/history?")
      ? {
          current_revision: "external",
          versions: [{ revision: old, saved_at: 1, bytes: 1024 * 1024 }],
        }
      : { revision: old, content: "学习<script>".repeat(20000) };
  await get("page-history").handlers.click();
  await get("history-list").children[0].handlers.click();
  assert.match(get("history-status").textContent, /page changed/i);
  assert.equal(get("history-restore").disabled, true);
  assert.equal(
    get("history-preview").textContent.length,
    "学习<script>".repeat(20000).length,
  );
  await get("history-restore").handlers.click();
  assert.equal(get("editor").value, "Initial");
  get("history-close").handlers.click();
  state.dirty = true;
  get("editor").value = "Unsaved draft";
  context.api = async () => {
    throw new Error("Injected save failure");
  };
  await get("page-history").handlers.click();
  assert.equal(get("history-dialog").open, false);
  assert.equal(get("editor").value, "Unsaved draft");
  assert.equal(state.dirty, true);
});
test("dictionary captures editor selection and renders definitions as safe text without editing the draft", async () => {
  const { context, state, get } = harness();
  get("editor").value = "An ephemeral bloom";
  get("editor").selectionStart = 3;
  get("editor").selectionEnd = 12;
  context.document.activeElement = get("editor");
  state.dirty = true;
  get("editor").handlers.select();
  let route;
  context.api = async (url) => {
    route = url;
    return {
      word: "ephemeral",
      senses: [
        {
          pos: "adj.",
          definition: "<img src=x onerror=alert(1)>",
          example: "An ephemeral bloom.",
          syn: "temporary",
          ant: "lasting",
        },
      ],
    };
  };
  get("dictionary-open").handlers.pointerdown();
  await get("dictionary-open").handlers.click();
  assert.equal(route, "/api/dictionary?word=ephemeral");
  assert.equal(get("dictionary-panel").hidden, false);
  assert.match(
    texts(get("dictionary-results")),
    /<img src=x onerror=alert\(1\)>/,
  );
  assert.match(texts(get("dictionary-results")), /Synonyms: temporary/);
  assert.match(texts(get("dictionary-results")), /Antonyms: lasting/);
  assert.equal(get("dictionary-results").querySelectorAll("img").length, 0);
  assert.equal(get("editor").value, "An ephemeral bloom");
  assert.equal(state.dirty, true);
  get("dictionary-close").handlers.click();
  assert.equal(get("dictionary-panel").hidden, true);
});

test("dictionary preview selection, empty input and stale responses use actual event handlers", async () => {
  const { context, get, events } = harness();
  const text = new Node("#text", "学习");
  get("preview").append(text);
  context.window.getSelection = () => ({
    anchorNode: text,
    focusNode: text,
    toString: () => "学习",
  });
  events["document:selectionchange"]();
  const first = deferred(),
    second = deferred();
  let calls = 0;
  context.api = () => (++calls === 1 ? first.promise : second.promise);
  const pending = get("dictionary-open").handlers.click();
  assert.equal(get("dictionary-word").value, "学习");
  get("dictionary-word").value = "new";
  get("dictionary-word").handlers.input();
  const latest = get("dictionary-form").handlers.submit({
    preventDefault() {},
  });
  second.resolve({ word: "new", senses: [{ definition: "Newest" }] });
  await latest;
  first.resolve({ word: "学习", senses: [{ definition: "Old" }] });
  await pending;
  assert.equal(texts(get("dictionary-results")), "Newest");
  get("dictionary-word").value = "";
  await get("dictionary-form").handlers.submit({ preventDefault() {} });
  assert.match(get("dictionary-status").textContent, /Enter a word/);
  assert.equal(calls, 2);
  get("dictionary-word").value = "学习".repeat(81);
  await get("dictionary-form").handlers.submit({ preventDefault() {} });
  assert.match(get("dictionary-status").textContent, /240 UTF-8/);
  assert.equal(calls, 2);
});

test("dictionary errors, missing words and close during lookup keep the editor usable", async () => {
  const { context, get } = harness();
  get("dictionary-word").value = "missing";
  context.api = async () => ({
    word: "missing",
    senses: [],
    message: "No definition found.",
  });
  await get("dictionary-open").handlers.click();
  assert.match(get("dictionary-status").textContent, /No definition/);
  context.api = async () => {
    throw new Error("Local dictionary unavailable");
  };
  await get("dictionary-form").handlers.submit({ preventDefault() {} });
  assert.match(get("dictionary-status").textContent, /unavailable/);
  const response = deferred();
  context.api = () => response.promise;
  const pending = get("dictionary-form").handlers.submit({
    preventDefault() {},
  });
  get("dictionary-word").handlers.keydown({ key: "Escape" });
  response.resolve({ word: "late", senses: [{ definition: "Late" }] });
  await pending;
  assert.equal(get("dictionary-panel").hidden, true);
  assert.equal(get("dictionary-results").children.length, 0);
  assert.equal(get("editor").value, "Initial");
});
function harness() {
  const nodes = new Map(),
    events = {},
    stored = new Map();
  let serial = 0;
  const timers = new Map(),
    delays = new Map();
  const get = (id) => {
    if (!nodes.has(id)) nodes.set(id, new Node());
    return nodes.get(id);
  };
  const context = {
    URLSearchParams,
    TextEncoder,
    AbortController,
    console,
    innerWidth: 1200,
    setTimeout: (fn, delay) => {
      timers.set(++serial, fn);
      delays.set(serial, delay);
      return serial;
    },
    clearTimeout: (id) => timers.delete(id),
    document: {
      addEventListener: (name, fn) => {
        events["document:" + name] = fn;
      },
      getElementById: get,
      createElement: (tag) => new Node(tag),
      createTextNode: (text) => new Node("#text", text),
      createDocumentFragment: () => new Node("fragment"),
      querySelectorAll: () => [],
      querySelector: () => get("workspace"),
    },
    window: {
      addEventListener: (name, fn) => {
        events[name] = fn;
      },
    },
    localStorage: {
      getItem: (key) => stored.get(key),
      setItem: (key, value) => stored.set(key, value),
      removeItem: (key) => stored.delete(key),
    },
    history: {
      visits: 0,
      replaceState(_, __, address) {
        context.location.hash = address.startsWith("#") ? address : "";
      },
      pushState(_, __, address) {
        this.visits++;
        context.location.hash = address;
      },
    },
    location: { hash: "", pathname: "/" },
    navigator: { clipboard: { writeText: async () => {} } },
    confirm: () => true,
  };
  vm.createContext(context);
  for (const file of ["markdown.js", "diff.js", "app.js"]) {
    let source = fs.readFileSync(
      path.join(__dirname, "../static", file),
      "utf8",
    );
    if (file === "app.js")
      source = source.slice(0, source.lastIndexOf("start();"));
    vm.runInContext(source, context);
  }
  const state = vm.runInContext("state", context),
    markdown = vm.runInContext("WikiMarkdown", context);
  state.root = "/notebook";
  state.page = {
    id: "Home",
    title: "Home",
    content: "Initial",
    revision: "r1",
  };
  state.pages = [state.page, { id: "Other", title: "Other", revision: "r2" }];
  get("editor").value = "Initial";
  get("outline-panel").hidden = true;
  get("dictionary-panel").hidden = true;
  get("statistics-panel").hidden = true;
  const refresh = context.refresh;
  context.refresh = async () => {};
  return {
    context,
    state,
    get,
    events,
    stored,
    markdown,
    timers,
    delays,
    refresh,
  };
}
test("pinned pages persist, unpin, reload, and remain isolated by notebook", () => {
  const { context, state, get, stored } = harness();
  context.loadNavigation();
  context.renderNavigation();
  assert.match(texts(get("pinned-pages")), /No pinned pages/);
  assert.match(texts(get("recent-pages")), /No recent pages/);
  get("pin-page").handlers.click();
  assert.equal(get("pin-page").textContent, "★ Unpin page");
  assert.equal(texts(get("pinned-pages")), "★ Home");
  assert.deepEqual(JSON.parse(stored.get("leaf-navigation:/notebook")).pinned, [
    "Home",
  ]);
  const reload = harness();
  reload.stored.set(
    "leaf-navigation:/notebook",
    stored.get("leaf-navigation:/notebook"),
  );
  reload.context.loadNavigation();
  reload.context.renderNavigation();
  assert.equal(texts(reload.get("pinned-pages")), "★ Home");
  state.root = "/另一个 notebook";
  context.loadNavigation();
  context.renderNavigation();
  assert.match(texts(get("pinned-pages")), /No pinned pages/);
  get("pin-page").handlers.click();
  assert.ok(stored.has("leaf-navigation:/另一个 notebook"));
  state.root = "/notebook";
  context.loadNavigation();
  get("pin-page").handlers.click();
  assert.deepEqual(
    JSON.parse(stored.get("leaf-navigation:/notebook")).pinned,
    [],
  );
  assert.equal(get("pin-page").textContent, "☆ Pin page");
});

test("recent pages record successful opens only, deduplicate, cap at ten, and navigate through save guards", async () => {
  const { context, state, get, stored } = harness();
  state.pages = Array.from({ length: 12 }, (_, index) => ({
    id: "Page" + index,
    title: "Page" + index,
    revision: "r1",
  }));
  context.api = async (route) => ({
    id: decodeURIComponent(route.split("=")[1]),
    title: "Page",
    content: "Text",
    revision: "r1",
  });
  for (const page of state.pages)
    assert.equal(await context.openPage(page.id), true);
  let recent = JSON.parse(stored.get("leaf-navigation:/notebook")).recent;
  assert.equal(recent.length, 10);
  assert.equal(recent[0], "Page11");
  assert.equal(recent[9], "Page2");
  await context.openPage("Page5");
  recent = JSON.parse(stored.get("leaf-navigation:/notebook")).recent;
  assert.equal(recent[0], "Page5");
  assert.equal(new Set(recent).size, 10);
  const reload = harness();
  reload.state.pages = state.pages;
  reload.stored.set(
    "leaf-navigation:/notebook",
    stored.get("leaf-navigation:/notebook"),
  );
  reload.context.loadNavigation();
  reload.context.renderNavigation();
  assert.equal(
    reload.get("recent-pages").querySelectorAll("button").length,
    10,
  );
  assert.equal(reload.get("recent-pages").children[0].textContent, "Page5");
  state.dirty = true;
  get("editor").value = "Keep this draft";
  context.api = async () => {
    throw new Error("Save failed");
  };
  await get("recent-pages").children[1].handlers.click();
  assert.equal(state.page.id, "Page5");
  assert.equal(get("editor").value, "Keep this draft");
  assert.deepEqual(
    JSON.parse(stored.get("leaf-navigation:/notebook")).recent,
    recent,
  );
  state.dirty = false;
  assert.equal(await context.openPage("Page3"), false);
  assert.deepEqual(
    JSON.parse(stored.get("leaf-navigation:/notebook")).recent,
    recent,
  );
});

test("page shortcuts preserve renames, hide trashed pages, restore them, and safely render long Unicode names", async () => {
  const { context, state, get, stored } = harness();
  get("pin-page").handlers.click();
  context.ask("rename", "Home");
  get("prompt-value").value = "Notes/学习";
  context.api = async (route, body) => {
    if (route === "/api/rename") {
      assert.equal(body.id, "Home");
      state.pages[0] = { ...state.pages[0], id: body.destination };
      return {};
    }
    return {
      id: "Notes/学习",
      title: "学习",
      content: "Initial",
      revision: "r2",
    };
  };
  await get("prompt-form").handlers.submit({ preventDefault() {} });
  assert.deepEqual(JSON.parse(stored.get("leaf-navigation:/notebook")).pinned, [
    "Notes/学习",
  ]);
  assert.equal(texts(get("pinned-pages")), "★ Notes/学习");
  const page = state.pages.shift();
  context.renderNavigation();
  assert.match(texts(get("pinned-pages")), /No pinned pages/);
  state.pages.unshift(page);
  context.renderNavigation();
  assert.equal(texts(get("pinned-pages")), "★ Notes/学习");
  state.page = {
    id: "学习".repeat(60) + "<img>",
    title: "<script>bad</script>",
  };
  state.pages.push(state.page);
  get("pin-page").handlers.click();
  assert.match(texts(get("pinned-pages")), /<img>/);
  assert.equal(get("pinned-pages").querySelectorAll("img").length, 0);
  get("search").value = "unrelated";
  context.renderTree([]);
  context.renderNavigation();
  assert.equal(get("pinned-pages").querySelectorAll("button").length, 2);
  state.page = null;
  context.renderNavigation();
  assert.equal(get("pin-page").disabled, true);
});

test("pinned shortcuts open through the actual navigation handler and saved duplicate lists normalize", async () => {
  const { context, state, get, stored } = harness();
  stored.set(
    "leaf-navigation:/notebook",
    JSON.stringify({ pinned: ["Other", "Other"], recent: ["Home", "Home"] }),
  );
  context.loadNavigation();
  context.renderNavigation();
  assert.equal(get("pinned-pages").querySelectorAll("button").length, 1);
  assert.equal(get("recent-pages").querySelectorAll("button").length, 1);
  context.api = async () => ({
    id: "Other",
    title: "Other",
    content: "Opened",
    revision: "r2",
  });
  await get("pinned-pages").children[0].handlers.click();
  assert.equal(state.page.id, "Other");
  assert.equal(get("editor").value, "Opened");
  assert.equal(get("pin-page").textContent, "★ Unpin page");
  assert.deepEqual(JSON.parse(stored.get("leaf-navigation:/notebook")).recent, [
    "Other",
    "Home",
  ]);
});

test("shortcut storage failures are visible, preserve malformed data, and verify writes before success", () => {
  for (const raw of [
    "{broken",
    '{"pinned":null,"recent":[]}',
    '{"pinned":[12],"recent":[]}',
    '{"pinned":["../bad"],"recent":[]}',
  ]) {
    const { context, get, stored } = harness();
    stored.set("leaf-navigation:/notebook", raw);
    context.loadNavigation();
    get("pin-page").handlers.click();
    assert.match(
      get("shortcuts-status").textContent,
      /Could not load.*leaf-navigation:\/notebook/,
    );
    assert.equal(stored.get("leaf-navigation:/notebook"), raw);
    assert.equal(texts(get("pinned-pages")), "★ Home");
  }
  const { context, get, stored } = harness();
  context.loadNavigation();
  context.localStorage.setItem = () => {
    throw new Error("Quota exceeded");
  };
  get("pin-page").handlers.click();
  assert.match(
    get("shortcuts-status").textContent,
    /Could not save.*Quota exceeded/,
  );
  context.localStorage.setItem = () => {};
  get("pin-page").handlers.click();
  assert.match(get("shortcuts-status").textContent, /read-back verification/);
  context.localStorage.setItem = (key, value) => stored.set(key, value);
  get("pin-page").handlers.click();
  assert.equal(get("shortcuts-status").textContent, "");
  const unavailable = harness();
  unavailable.context.localStorage.getItem = () => {
    throw new Error("Storage disabled");
  };
  unavailable.context.loadNavigation();
  unavailable.context.renderNavigation();
  assert.match(
    unavailable.get("shortcuts-status").textContent,
    /Storage disabled/,
  );
});

test("saved searches persist exact queries, reload per notebook, rename duplicates, and confirm deletion", () => {
  const { context, state, get, stored } = harness();
  context.loadSavedSearches();
  context.renderSavedSearches();
  assert.equal(get("save-search").disabled, true);
  assert.match(texts(get("saved-search-list")), /No saved searches/);
  const query = '  tag:学习 path:"My Projects"  design ';
  get("search").value = query;
  get("search").handlers.input();
  assert.equal(get("save-search").disabled, false);
  get("save-search").handlers.click();
  get("saved-search-name").value = "学习 projects";
  get("saved-search-form").handlers.submit({ preventDefault() {} });
  assert.equal(get("saved-search-dialog").open, false);
  assert.deepEqual(JSON.parse(stored.get("leaf-searches:/notebook")), [
    { name: "学习 projects", query },
  ]);
  const reload = harness();
  reload.stored.set(
    "leaf-searches:/notebook",
    stored.get("leaf-searches:/notebook"),
  );
  reload.context.loadSavedSearches();
  reload.context.renderSavedSearches();
  assert.match(texts(reload.get("saved-search-list")), /学习 projects/);
  get("save-search").handlers.click();
  assert.equal(get("saved-search-title").textContent, "Rename saved search");
  get("saved-search-name").value = "Renamed";
  get("saved-search-form").handlers.submit({ preventDefault() {} });
  assert.equal(JSON.parse(stored.get("leaf-searches:/notebook")).length, 1);
  assert.equal(
    JSON.parse(stored.get("leaf-searches:/notebook"))[0].query,
    query,
  );
  state.root = "/other";
  context.loadSavedSearches();
  context.renderSavedSearches();
  assert.match(texts(get("saved-search-list")), /No saved searches/);
  state.root = "/notebook";
  context.loadSavedSearches();
  context.renderSavedSearches();
  const remove =
    get("saved-search-list").children[0].querySelectorAll("button")[2];
  context.confirm = () => false;
  remove.handlers.click();
  assert.equal(JSON.parse(stored.get("leaf-searches:/notebook")).length, 1);
  context.confirm = () => true;
  remove.handlers.click();
  assert.deepEqual(JSON.parse(stored.get("leaf-searches:/notebook")), []);
});

test("saved search selection runs immediately, clears separate tag filters, and preserves dirty editor drafts", async () => {
  const { context, state, get, stored } = harness();
  const query = 'tag:work path:"My Projects" 学习';
  stored.set(
    "leaf-searches:/notebook",
    JSON.stringify([{ name: "Work", query }]),
  );
  context.loadSavedSearches();
  context.renderSavedSearches();
  vm.runInContext("selectedTag = 'reading'", context);
  get("tag-filter").value = "reading";
  state.dirty = true;
  get("editor").value = "Unsaved draft";
  const calls = [];
  context.api = async (route) => {
    calls.push(route);
    return { pages: [{ id: "Other", title: "Other", tags: ["work"] }] };
  };
  await get("saved-search-list")
    .children[0].querySelectorAll("button")[0]
    .handlers.click();
  assert.deepEqual(calls, ["/api/state?q=" + encodeURIComponent(query)]);
  assert.equal(get("search").value, query);
  assert.equal(get("tag-filter").value, "");
  assert.equal(get("tree").querySelectorAll("button").length, 1);
  assert.equal(get("editor").value, "Unsaved draft");
  assert.equal(state.dirty, true);
  assert.equal(state.page.id, "Home");
  const pending = deferred();
  context.api = () => pending.promise;
  const search = context.restoreSavedSearch(query);
  get("search").value = "new";
  get("search").handlers.input();
  pending.resolve({ pages: [{ id: "Stale", title: "Stale" }] });
  await search;
  assert.doesNotMatch(texts(get("tree")), /Stale/);
  context.api = async () => {
    throw new Error("Search unavailable");
  };
  await context.restoreSavedSearch(query);
  assert.match(get("message").textContent, /Search unavailable/);
});

test("saved search names validate, render safely, rename via controls, and retain input on cancellation", () => {
  const { context, get, stored } = harness();
  get("search").value = "one";
  get("save-search").handlers.click();
  get("saved-search-name").value = " ";
  get("saved-search-form").handlers.submit({ preventDefault() {} });
  assert.match(get("saved-search-error").textContent, /1–120/);
  get("saved-search-name").value = "<img>学习";
  get("saved-search-form").handlers.submit({ preventDefault() {} });
  assert.equal(get("saved-search-list").querySelectorAll("img").length, 0);
  get("search").value = "two";
  get("save-search").handlers.click();
  get("saved-search-name").value = "<IMG>学习";
  get("saved-search-form").handlers.submit({ preventDefault() {} });
  assert.match(get("saved-search-error").textContent, /already uses that name/);
  assert.equal(JSON.parse(stored.get("leaf-searches:/notebook")).length, 1);
  get("saved-search-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(get("saved-search-dialog").open, false);
  assert.equal(get("saved-search-name").value, "<IMG>学习");
  get("saved-search-list")
    .children[0].querySelectorAll("button")[1]
    .handlers.click();
  get("saved-search-name").value = "Renamed";
  get("saved-search-form").handlers.submit({ preventDefault() {} });
  assert.equal(
    JSON.parse(stored.get("leaf-searches:/notebook"))[0].name,
    "Renamed",
  );
});

test("saved search storage errors preserve data and input, verify writes, and allow retries", () => {
  for (const raw of [
    "{bad",
    "{}",
    '[{"name":"X","query":12}]',
    '[{"name":"X","query":"a"},{"name":"x","query":"b"}]',
  ]) {
    const { context, get, stored } = harness();
    stored.set("leaf-searches:/notebook", raw);
    context.loadSavedSearches();
    context.renderSavedSearches();
    assert.match(
      get("saved-search-status").textContent,
      /Could not load.*leaf-searches:\/notebook/,
    );
    get("search").value = "work";
    get("save-search").handlers.click();
    get("saved-search-form").handlers.submit({ preventDefault() {} });
    assert.equal(stored.get("leaf-searches:/notebook"), raw);
    assert.match(texts(get("saved-search-list")), /work/);
  }
  const { context, get, stored } = harness();
  context.loadSavedSearches();
  get("search").value = "work";
  get("save-search").handlers.click();
  get("saved-search-name").value = "My work";
  context.localStorage.setItem = () => {
    throw new Error("Quota exceeded");
  };
  get("saved-search-form").handlers.submit({ preventDefault() {} });
  assert.equal(get("saved-search-dialog").open, true);
  assert.equal(get("saved-search-name").value, "My work");
  assert.match(get("saved-search-error").textContent, /Quota exceeded/);
  context.localStorage.setItem = () => {};
  get("saved-search-form").handlers.submit({ preventDefault() {} });
  assert.match(get("saved-search-error").textContent, /read-back verification/);
  context.localStorage.setItem = (key, value) => stored.set(key, value);
  get("saved-search-form").handlers.submit({ preventDefault() {} });
  assert.equal(get("saved-search-dialog").open, false);
  assert.equal(get("saved-search-status").textContent, "");
  assert.equal(JSON.parse(stored.get("leaf-searches:/notebook")).length, 1);
});

test("saved search limits and unavailable storage produce actionable diagnostics without altering shortcuts", () => {
  const { context, get, stored } = harness();
  const rows = Array.from({ length: 100 }, (_, index) => ({
    name: "Name" + index,
    query: "Query" + index,
  }));
  stored.set("leaf-searches:/notebook", JSON.stringify(rows));
  stored.set("leaf-navigation:/notebook", '{"pinned":["Home"],"recent":[]}');
  context.loadSavedSearches();
  context.renderSavedSearches();
  get("search").value = "extra";
  get("save-search").handlers.click();
  get("saved-search-form").handlers.submit({ preventDefault() {} });
  assert.match(get("saved-search-error").textContent, /100 searches/);
  assert.equal(JSON.parse(stored.get("leaf-searches:/notebook")).length, 100);
  get("saved-search-cancel").handlers.click();
  get("search").value = "x".repeat(4097);
  get("save-search").handlers.click();
  get("saved-search-form").handlers.submit({ preventDefault() {} });
  assert.match(get("saved-search-error").textContent, /4,096/);
  assert.equal(
    stored.get("leaf-navigation:/notebook"),
    '{"pinned":["Home"],"recent":[]}',
  );
  const unavailable = harness();
  unavailable.context.localStorage.getItem = () => {
    throw new Error("Storage disabled");
  };
  unavailable.context.loadSavedSearches();
  unavailable.context.renderSavedSearches();
  assert.match(
    unavailable.get("saved-search-status").textContent,
    /Storage disabled/,
  );
});

test("attachment manager renders empty, Unicode, missing, unreferenced and failed-preview images with pagination", async () => {
  const { context, get } = harness();
  context.api = async () => ({ attachments: [] });
  await get("attachments-open").handlers.click();
  assert.match(texts(get("attachments-results")), /No attachments/);
  const rows = Array.from({ length: 45 }, (_, index) => ({
    page: "Notes/学习",
    file: "image" + index + ".png",
    bytes: 2048,
    referenced: false,
  }));
  rows[0] = {
    page: "Notes/学习",
    file: "<img>.png",
    bytes: 64,
    referenced: true,
  };
  rows[1].missing = true;
  rows[2].error = "Image exceeds the 5 MiB serving limit.";
  context.api = async () => ({ attachments: rows });
  await get("attachments-refresh").handlers.click();
  assert.equal(get("attachments-results").children.length, 40);
  assert.match(
    texts(get("attachments-results")),
    /No current reference · history not checked/,
  );
  assert.match(texts(get("attachments-results")), /Missing or excluded image/);
  assert.match(texts(get("attachments-results")), /5 MiB/);
  const images = get("attachments-results").querySelectorAll("img");
  assert.equal(images[0].alt, "<img>.png");
  assert.equal(
    images[0].src,
    "/api/attachment?" +
      new URLSearchParams({ page: "Notes/学习", file: "<img>.png" }),
  );
  images[0].handlers.error();
  assert.equal(images[0].hidden, true);
  assert.match(
    texts(get("attachments-results")),
    /Could not preview Notes\/学习.attachments/,
  );
  get("attachments-more").handlers.click();
  assert.equal(get("attachments-results").children.length, 45);
  assert.equal(get("attachments-more").hidden, true);
  get("attachments-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(get("attachments-dialog").open, false);
});

test("attachment manager keeps editor drafts on save failures, navigates safely, and ignores stale responses", async () => {
  const { context, state, get } = harness();
  state.dirty = true;
  get("editor").value = "Draft";
  context.api = async () => {
    throw new Error("Save denied");
  };
  await get("attachments-open").handlers.click();
  assert.equal(get("attachments-dialog").open, false);
  assert.equal(get("editor").value, "Draft");
  state.dirty = false;
  const first = deferred();
  context.api = () => first.promise;
  const opening = get("attachments-open").handlers.click();
  await Promise.resolve();
  await Promise.resolve();
  get("attachments-close").handlers.click();
  first.resolve({ attachments: [{ page: "Other", file: "stale.png" }] });
  await opening;
  assert.doesNotMatch(texts(get("attachments-results")), /stale/);
  context.api = async () => ({
    attachments: [
      { page: "Other", file: "image.png", bytes: 10, referenced: true },
    ],
  });
  await get("attachments-open").handlers.click();
  context.api = async () => {
    throw new Error("Unreadable folder");
  };
  await get("attachments-refresh").handlers.click();
  assert.match(
    get("attachments-error").textContent,
    /Unreadable folder.*Refresh/,
  );
  context.api = async () => ({
    id: "Other",
    title: "Other",
    content: "Opened",
    revision: "r2",
  });
  await get("attachments-results")
    .querySelectorAll("button")[0]
    .handlers.click();
  assert.equal(state.page.id, "Other");
  assert.equal(get("attachments-dialog").open, false);
});

test("backup dialog downloads JSON, validates a file, restores a sibling and retains the current editor", async () => {
  const { context, state, get } = harness();
  let downloaded, restored;
  context.WikiExport = {
    download: (...args) => {
      downloaded = args;
    },
  };
  context.fetch = async () => ({
    ok: true,
    text: async () => '{"format":"leaf-wiki-backup"}',
  });
  await get("backup-open").handlers.click();
  assert.equal(get("backup-dialog").open, true);
  await get("backup-download").handlers.click();
  assert.equal(downloaded[1], "LeafWiki-backup.json");
  assert.equal(downloaded[2], "application/json;charset=utf-8");
  const bundle = { format: "leaf-wiki-backup", version: 1, files: [] };
  get("backup-file").files = [
    { size: 100, text: async () => JSON.stringify(bundle) },
  ];
  context.api = async (route, payload) => {
    if (route === "/api/backup/validate") return { files: 2, bytes: 4096 };
    restored = payload;
    return { files: 2, path: "/Restored 学习" };
  };
  await get("backup-validate").handlers.click();
  assert.equal(get("backup-restore").disabled, false);
  get("backup-name").value = "Restored 学习";
  await get("backup-restore").handlers.click();
  assert.equal(restored.name, "Restored 学习");
  assert.match(
    get("backup-status").textContent,
    /restored and verified at \/Restored 学习/,
  );
  assert.equal(state.page.id, "Home");
  assert.equal(get("editor").value, "Initial");
  get("backup-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(get("backup-dialog").open, false);
});

test("history cleanup previews, confirms and rejects stale plans", async () => {
  const { context, get } = harness();
  const calls = [];
  let plan = { versions: 9, pages: 2, files: 8, bytes: 3145728, revision: "p" };
  let failure;
  context.api = async (route, body) => {
    calls.push([route, body.keep_days, body.revision]);
    if (failure) throw failure;
    return plan;
  };
  let answer = false;
  context.confirm = () => answer;
  get("cleanup-days").value = "7";
  await get("backup-open").handlers.click();
  assert.equal(get("cleanup-apply").disabled, true);
  await get("cleanup-preview").handlers.click();
  const status = get("backup-status");
  assert.match(status.textContent, /Would delete: 9 old.*2 pages.*3\.0 MiB/);
  assert.equal(get("cleanup-apply").disabled, false);
  await get("cleanup-apply").handlers.click();
  assert.equal(calls.length, 1);
  answer = true;
  await get("cleanup-apply").handlers.click();
  assert.deepEqual(calls[1], ["/api/history/cleanup", 7, "p"]);
  assert.match(status.textContent, /^Deleted: 9/);
  assert.equal(get("cleanup-apply").disabled, true);
  await get("cleanup-preview").handlers.click();
  get("cleanup-days").handlers.change();
  assert.equal(get("cleanup-apply").disabled, true);
  await get("cleanup-preview").handlers.click();
  failure = new Error("History changed. Preview the cleanup again.");
  await get("cleanup-apply").handlers.click();
  assert.match(get("backup-error").textContent, /Preview the cleanup again/);
  assert.equal(get("cleanup-apply").disabled, true);
  failure = null;
  plan = { versions: 0, pages: 0, files: 0, bytes: 0, revision: "e" };
  await get("cleanup-preview").handlers.click();
  assert.equal(status.textContent, "Nothing to clean up.");
  assert.equal(get("cleanup-apply").disabled, true);
});
test("backup failures retain selected files and folder names, block dismissal while busy, and invalidate changed files", async () => {
  const { context, state, get } = harness();
  state.dirty = true;
  context.api = async () => {
    throw new Error("Save denied");
  };
  await get("backup-open").handlers.click();
  assert.equal(get("backup-dialog").open, false);
  state.dirty = false;
  await get("backup-open").handlers.click();
  await get("backup-validate").handlers.click();
  assert.match(get("backup-error").textContent, /Choose a Leaf Wiki/);
  get("backup-file").files = [{ size: 64 * 1024 * 1024 }];
  await get("backup-validate").handlers.click();
  assert.match(get("backup-error").textContent, /63 MiB/);
  get("backup-file").files = [{ size: 10, text: async () => "{broken" }];
  await get("backup-validate").handlers.click();
  assert.equal(get("backup-restore").disabled, true);
  const selected = { size: 10, text: async () => "{}" };
  get("backup-file").files = [selected];
  const pending = deferred();
  context.api = () => pending.promise;
  const validating = get("backup-validate").handlers.click();
  await Promise.resolve();
  await Promise.resolve();
  get("backup-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(get("backup-dialog").open, true);
  pending.resolve({ files: 1, bytes: 10 });
  await validating;
  get("backup-name").value = "Keep this name";
  context.api = async () => {
    throw new Error("Destination exists");
  };
  await get("backup-restore").handlers.click();
  assert.match(get("backup-error").textContent, /Destination exists/);
  assert.equal(get("backup-file").files[0], selected);
  assert.equal(get("backup-name").value, "Keep this name");
  get("backup-file").files = [{ size: 10 }];
  await get("backup-restore").handlers.click();
  assert.match(get("backup-error").textContent, /Validate it again/);
  assert.equal(get("backup-restore").disabled, true);
  context.fetch = async () => ({
    ok: false,
    json: async () => ({ error: "Read denied: image.png" }),
  });
  await get("backup-download").handlers.click();
  assert.match(get("backup-error").textContent, /Read denied: image.png/);
  assert.equal(get("backup-status").textContent, "Backup failed.");
});

test("folder move dialog previews, confirms, relocates shortcuts and opens the moved current page", async () => {
  const { context, state, get, stored } = harness();
  state.page = {
    id: "Old/学习",
    title: "学习",
    content: "Text",
    revision: "r1",
  };
  state.pages = [state.page];
  context.loadNavigation();
  get("pin-page").handlers.click();
  get("folder-open").handlers.click();
  assert.equal(get("folder-source").value, "Old");
  get("folder-destination").value = "Archive/新";
  const calls = [];
  context.api = async (route, payload) => {
    calls.push([route, payload]);
    if (route === "/api/folder/preview")
      return { revision: "token", pages: 2, images: 1, linked_pages: 3 };
    if (route === "/api/folder/move") {
      state.pages = [{ id: "Archive/新/学习", title: "学习", revision: "r2" }];
      return { moved: 2, mapping: { "Old/学习": "Archive/新/学习" } };
    }
    return {
      id: "Archive/新/学习",
      title: "学习",
      content: "Moved",
      revision: "r2",
    };
  };
  await get("folder-preview").handlers.click();
  assert.match(
    get("folder-status").textContent,
    /2 pages · 1 images · 3 linked pages/,
  );
  assert.equal(get("folder-move").disabled, false);
  await get("folder-move").handlers.click();
  assert.equal(calls[1][1].revision, "token");
  assert.equal(state.page.id, "Archive/新/学习");
  assert.deepEqual(JSON.parse(stored.get("leaf-navigation:/notebook")).pinned, [
    "Archive/新/学习",
  ]);
  assert.match(get("folder-status").textContent, /moved and verified/);
  get("folder-close").handlers.click();
  assert.equal(get("folder-dialog").open, false);
});

test("folder move preserves drafts and names on failure, invalidates previews, and prevents dismissal while busy", async () => {
  const { context, state, get } = harness();
  get("folder-open").handlers.click();
  get("folder-source").value = "Old";
  get("folder-destination").value = "New";
  state.dirty = true;
  get("editor").value = "Unsaved";
  context.api = async () => {
    throw new Error("Save denied");
  };
  await get("folder-preview").handlers.click();
  assert.match(get("folder-error").textContent, /Save denied/);
  assert.equal(get("editor").value, "Unsaved");
  assert.equal(get("folder-destination").value, "New");
  state.dirty = false;
  const pending = deferred();
  context.api = () => pending.promise;
  const previewing = get("folder-preview").handlers.click();
  await Promise.resolve();
  await Promise.resolve();
  get("folder-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(get("folder-dialog").open, true);
  pending.resolve({ revision: "token", pages: 1, images: 0, linked_pages: 0 });
  await previewing;
  get("folder-destination").value = "Elsewhere";
  get("folder-destination").handlers.input();
  assert.equal(get("folder-move").disabled, true);
  context.api = async () => ({
    revision: "token",
    pages: 1,
    images: 0,
    linked_pages: 0,
  });
  await get("folder-preview").handlers.click();
  context.api = async () => {
    throw new Error("Notebook changed. Preview again.");
  };
  await get("folder-move").handlers.click();
  assert.match(get("folder-error").textContent, /Notebook changed/);
  assert.equal(get("folder-move").disabled, true);
  assert.equal(state.page.id, "Home");
  get("folder-close").handlers.click();
  assert.equal(get("folder-dialog").open, false);
});

test("page statistics count Unicode source words and code points with defined reading-time boundaries", () => {
  const { markdown } = harness();
  const count = (text) =>
    markdown.statistics(
      text,
      "Home",
      markdown.render(text, "Home", new Set(), () => {}),
    );
  assert.equal(count("").words, 0);
  assert.equal(count("").characters, 0);
  assert.equal(count("").readingMinutes, 0);
  const text = "Hello can't café cafe\u0301 学习123 🙂\n";
  const result = count(text);
  assert.equal(result.words, 5);
  assert.equal(result.characters, Array.from(text).length);
  assert.equal(result.readingMinutes, 1);
  assert.equal(count("word ".repeat(200)).readingMinutes, 1);
  assert.equal(count("word ".repeat(201)).readingMinutes, 2);
  assert.equal(count("--- | :---: | 🙂").words, 0);
});

test("page statistics use rendered headings, distinct wiki targets, and image occurrences while excluding code", () => {
  const { markdown } = harness();
  const text =
    "# Title\n## Section\n\n[[Other]] [[Other#next|Again]] [[Missing]] [[Home]] [[#section]]\n" +
    "[external](https://example.com)\n![x](Home.attachments/a.png) ![x](Home.attachments/a.png)\n" +
    "`[[Code]]`\n\n```\n# Hidden\n[[Fenced]]\n![code](Home.attachments/code.png)\n```\n\n" +
    "    # Indented\n    [[Indented]]";
  const frame = markdown.render(
    text,
    "Home",
    new Set(["Home", "Other"]),
    () => {},
  );
  const result = markdown.statistics(text, "Home", frame);
  assert.equal(result.headings, 2);
  assert.equal(result.outgoing, 2);
  assert.equal(result.images, 2);
  assert.ok(result.words > 0);
  assert.equal(frame.querySelectorAll("script").length, 0);
});

test("statistics panel updates through actual typing, agrees with footer, and resets on page transitions", async () => {
  const { context, state, get } = harness();
  context.preview();
  get("statistics-toggle").handlers.click();
  assert.equal(get("statistics-panel").hidden, false);
  assert.equal(get("statistics-words").textContent, "1");
  get("editor").setSelectionRange(0, get("editor").value.length);
  get("editor").setRangeText("# Hello\nWorld", 0, get("editor").value.length);
  get("editor").handlers.input();
  assert.equal(get("statistics-words").textContent, "2");
  assert.equal(get("word-count").textContent, "2 words");
  assert.equal(get("statistics-headings").textContent, "1");
  assert.equal(
    get("statistics-characters").textContent,
    String(Array.from("# Hello\nWorld").length),
  );
  context.backlinks([{ id: "One" }, { id: "One" }, { id: "Two" }]);
  assert.equal(get("statistics-backlinks").textContent, "2");
  state.dirty = false;
  context.api = async () => ({
    id: "Other",
    title: "Other",
    revision: "r2",
    content: "",
    backlinks: [],
  });
  await context.openPage("Other");
  assert.equal(get("statistics-words").textContent, "0");
  assert.equal(get("statistics-headings").textContent, "0");
  assert.equal(get("statistics-backlinks").textContent, "0");
  assert.equal(get("statistics-reading").textContent, "0 minutes");
  get("statistics-close").handlers.click();
  assert.equal(get("statistics-panel").hidden, true);
  assert.equal(get("statistics-toggle").focused, true);
  state.page = null;
  context.preview();
  context.renderStatistics();
  assert.equal(get("statistics-images").textContent, "0");
});

test("page statistics survive successful saves and revision conflicts without changing the draft", async () => {
  const { context, state, get } = harness();
  get("editor").value = "Two words";
  get("editor").handlers.input();
  context.api = async () => ({ revision: "saved", tags: [] });
  assert.equal(await context.save(), true);
  assert.equal(get("statistics-words").textContent, "2");
  assert.equal(get("word-count").textContent, "2 words");
  get("editor").setRangeText(
    " another",
    get("editor").value.length,
    get("editor").value.length,
  );
  get("editor").handlers.input();
  context.api = async () => {
    const error = new Error("File changed");
    error.status = 409;
    throw error;
  };
  assert.equal(await context.save(), false);
  assert.equal(state.blocked, true);
  assert.equal(get("statistics-words").textContent, "3");
  assert.equal(get("editor").value, "Two words another");
});

test("Markdown formatting buttons wrap Unicode selections, preserve neighboring text, and support undo", () => {
  for (const [kind, prefix, suffix] of [
    ["bold", "**", "**"],
    ["italic", "*", "*"],
    ["link", "[[", "]]"],
    ["code", "`", "`"],
    ["strike", "~~", "~~"],
  ]) {
    const { get, state, stored } = harness();
    get("editor").value = "before 学习 after";
    get("editor").setSelectionRange(7, 9);
    let prevented = false;
    get("format-" + kind).handlers.pointerdown({
      preventDefault() {
        prevented = true;
      },
    });
    assert.equal(prevented, true);
    get("format-" + kind).handlers.click();
    assert.equal(
      get("editor").value,
      "before " + prefix + "学习" + suffix + " after",
    );
    assert.equal(get("editor").selectionStart, 7 + prefix.length);
    assert.equal(get("editor").selectionEnd, 9 + prefix.length);
    assert.equal(get("editor").focused, true);
    assert.equal(state.dirty, true);
    assert.equal(
      JSON.parse(stored.get("leaf-draft:/notebook:Home")).content,
      get("editor").value,
    );
    get("format-undo").handlers.click();
    assert.equal(get("editor").value, "before 学习 after");
    assert.equal(get("editor").selectionStart, 7);
    assert.equal(get("editor").selectionEnd, 9);
    assert.equal(get("format-undo").disabled, true);
  }
});

test("Markdown line formatting handles partial selections, trailing newlines, empty first lines and completed tasks", () => {
  const { context, get } = harness();
  const heading = context.formatEdit("heading", "one\n\ntwo\nthree", 1, 9);
  assert.equal(heading.replacement, "# one\n\n# two");
  const task = context.formatEdit("task", "- item\n- [x] Done\nlast", 0, 17);
  assert.equal(task.replacement, "- [ ] item\n- [x] Done");
  for (const [kind, expected, offset] of [
    ["heading", "# Heading", 2],
    ["task", "- [ ] Task", 6],
  ]) {
    get("editor").value = "\nnext";
    get("editor").setSelectionRange(0, 0);
    get("format-" + kind).handlers.click();
    assert.equal(get("editor").value, expected + "\nnext");
    assert.equal(get("editor").selectionStart, offset);
    get("format-undo").handlers.click();
    assert.equal(get("editor").value, "\nnext");
  }
  get("editor").value = "- [x] Done";
  get("editor").setSelectionRange(0, 0);
  get("format-task").handlers.click();
  assert.equal(get("editor").value, "- [x] Done");
});

test("Markdown code formatting chooses safe fences and table templates never discard selected text", () => {
  const { get, markdown } = harness();
  for (const text of ["line one\n```\nline two", "`literal`"]) {
    get("editor").value = text;
    get("editor").setSelectionRange(0, text.length);
    get("format-code").handlers.click();
    const frame = markdown.render(
      get("editor").value,
      "Home",
      new Set(),
      () => {},
    );
    assert.equal(frame.querySelectorAll("pre").length, 1);
    assert.equal(frame.querySelectorAll("code")[0].textContent, text);
    get("format-undo").handlers.click();
    assert.equal(get("editor").value, text);
  }
  get("editor").value = "keep this text";
  get("editor").setSelectionRange(5, 9);
  get("format-table").handlers.click();
  assert.match(get("editor").value, /keep \n\n\| Column 1/);
  assert.match(get("editor").value, /\n\nthis text$/);
  assert.equal(
    markdown
      .render(get("editor").value, "Home", new Set(), () => {})
      .querySelectorAll("table").length,
    1,
  );
  assert.equal(
    get("editor").value.slice(
      get("editor").selectionStart,
      get("editor").selectionEnd,
    ),
    "Column 1",
  );
  get("format-undo").handlers.click();
  assert.equal(get("editor").value, "keep this text");
});

test("Markdown formatting uses native insertion when supported, verifies it, and visibly falls back on failure", () => {
  const { context, get } = harness();
  const editor = get("editor");
  editor.value = "text";
  editor.setSelectionRange(0, 4);
  context.document.execCommand = (command, ui, text) => {
    assert.equal(command, "insertText");
    assert.equal(ui, false);
    editor.setRangeText(text, editor.selectionStart, editor.selectionEnd);
    editor.handlers.input();
    return true;
  };
  get("format-bold").handlers.click();
  assert.equal(editor.value, "**text**");
  assert.match(get("format-status").textContent, /browser’s Undo/);
  get("format-undo").handlers.click();
  assert.equal(editor.value, "text");
  editor.setSelectionRange(0, 4);
  context.document.execCommand = () => {
    throw new Error("Command unavailable");
  };
  get("format-italic").handlers.click();
  assert.equal(editor.value, "*text*");
  assert.match(get("format-status").textContent, /Command unavailable/);
  get("format-undo").handlers.click();
  assert.equal(editor.value, "text");
  editor.setSelectionRange(0, 4);
  context.document.execCommand = () => true;
  get("format-bold").handlers.click();
  assert.equal(editor.value, "**text**");
});

test("formatting respects busy editors, validates wiki names, invalidates undo on typing and saves normally", async () => {
  const { context, state, get } = harness();
  const editor = get("editor");
  editor.value = "hello";
  editor.setSelectionRange(0, 5);
  state.loading = true;
  get("format-bold").handlers.click();
  assert.equal(editor.value, "hello");
  state.loading = false;
  editor.readOnly = true;
  get("format-bold").handlers.click();
  assert.equal(editor.value, "hello");
  editor.readOnly = false;
  editor.value = "bad\nname";
  editor.setSelectionRange(0, 8);
  get("format-link").handlers.click();
  assert.equal(editor.value, "bad\nname");
  assert.match(get("format-status").textContent, /valid wiki page name/);
  editor.value = "hello";
  editor.setSelectionRange(0, 5);
  get("format-bold").handlers.click();
  let saved;
  context.api = async (route, body) => {
    saved = body;
    return { revision: "r2", tags: [] };
  };
  assert.equal(await context.save(), true);
  assert.equal(saved.content, "**hello**");
  editor.setRangeText("!", editor.value.length, editor.value.length);
  editor.handlers.input();
  assert.equal(get("format-undo").disabled, true);
  get("format-undo").handlers.click();
  assert.equal(editor.value, "**hello**!");
  context.api = async () => ({
    id: "Other",
    title: "Other",
    content: "",
    revision: "r2",
  });
  state.dirty = false;
  await context.openPage("Other");
  assert.equal(get("format-undo").disabled, true);
});

test("image options render safe captions and fixed width classes while preserving legacy and malformed images", () => {
  const { markdown } = harness();
  const caption = '学习 "quote" <script>bad</script> | [[Other]]';
  for (const width of ["small", "medium", "full"]) {
    const source =
      "![Diagram](Home.attachments/test.png){width=" +
      width +
      " caption=" +
      JSON.stringify(caption) +
      "}";
    const frame = markdown.render(source, "Home", new Set(), () => {});
    const wrapper = frame
      .querySelectorAll("span")
      .find((node) => node.className === "wiki-image image-" + width);
    assert.ok(wrapper);
    assert.equal(wrapper.getAttribute("role"), "figure");
    assert.equal(wrapper.children[1].textContent, caption);
    assert.equal(frame.querySelectorAll("script").length, 0);
    assert.equal(frame.querySelectorAll("a").length, 0);
    assert.equal(frame.querySelectorAll("img")[0].alt, "Diagram");
  }
  const legacy = markdown.render(
    "![x](Home.attachments/test.png)",
    "Home",
    new Set(),
    () => {},
  );
  assert.equal(legacy.querySelectorAll("img").length, 1);
  assert.equal(legacy.querySelectorAll("span").length, 0);
  const invalid = markdown.render(
    '![x](Home.attachments/test.png){width=giant caption="bad"}',
    "Home",
    new Set(),
    () => {},
  );
  assert.match(texts(invalid), /width=giant/);
  assert.match(
    invalid.querySelectorAll("img")[0].title,
    /Invalid image options/,
  );
});

test("image source extraction excludes code and unsupported paths and returns exact CRLF offsets", () => {
  const { markdown } = harness();
  const image =
    '![学习](Home.attachments/a.png){width=small caption="Caption"}';
  const source =
    "# Heading\r\n" +
    image +
    "\r\n\r\n`![hidden](Home.attachments/code.png)`\r\n" +
    "\r\n```\r\n![hidden](Home.attachments/fence.png)\r\n```\r\n" +
    "\r\n    ![hidden](Home.attachments/indent.png)\r\n\r\n![bad](https://example.com/a.png)";
  const items = markdown.images(source, "Home");
  assert.equal(items.length, 1);
  assert.equal(source.slice(items[0].start, items[0].end), image);
  assert.equal(items[0].options.caption, "Caption");
  assert.equal(
    markdown.images("`multiline\n![hidden](Home.attachments/code.png)`", "Home")
      .length,
    0,
  );
});

test("image options choose individual occurrences, preserve surrounding Markdown, support undo and autosave", async () => {
  const { context, state, get, markdown } = harness();
  const image = "![Image](Home.attachments/a.png)";
  const source = "Before\n" + image + "\n" + image + "\nAfter";
  const editor = get("editor");
  editor.value = source;
  editor.setSelectionRange(
    source.lastIndexOf(image),
    source.lastIndexOf(image),
  );
  get("image-options-open").handlers.click();
  assert.equal(get("image-options-image").value, "1");
  const caption = '学习 "quotes" | [[Other]] #tag `literal`';
  get("image-options-caption").value = caption;
  get("image-options-width").value = "medium";
  get("image-options-form").handlers.submit({ preventDefault() {} });
  assert.equal(get("image-options-dialog").open, false);
  assert.equal(state.dirty, true);
  const items = markdown.images(editor.value, "Home");
  assert.equal(items.length, 2);
  assert.equal(items[0].options.length, 0);
  assert.equal(items[1].options.caption, caption);
  assert.equal(items[1].options.width, "medium");
  assert.ok(editor.value.startsWith("Before\n" + image + "\n"));
  assert.ok(editor.value.endsWith("\nAfter"));
  assert.doesNotMatch(editor.value.slice(items[1].start), /\[\[Other\]\]/);
  let saved;
  context.api = async (route, body) => {
    saved = body;
    return { revision: "r2", tags: [] };
  };
  assert.equal(await context.save(), true);
  assert.equal(saved.content, editor.value);
  get("format-undo").handlers.click();
  assert.equal(editor.value, source);
});

test("image options retain fields on stale drafts, malformed metadata and locked editors", () => {
  const { get } = harness();
  const editor = get("editor");
  get("image-options-open").handlers.click();
  assert.equal(get("image-options-dialog").open, false);
  editor.value = "![x](Home.attachments/a.png)";
  editor.setSelectionRange(0, 0);
  get("image-options-open").handlers.click();
  get("image-options-caption").value = "Keep caption";
  editor.value += "\nNewer draft";
  get("image-options-form").handlers.submit({ preventDefault() {} });
  assert.match(get("image-options-error").textContent, /editor changed/);
  assert.match(editor.value, /Newer draft/);
  assert.equal(get("image-options-caption").value, "Keep caption");
  get("image-options-cancel").handlers.click();
  editor.value = "![x](Home.attachments/a.png){width=giant}";
  get("image-options-open").handlers.click();
  get("image-options-form").handlers.submit({ preventDefault() {} });
  assert.match(get("image-options-error").textContent, /Repair invalid/);
  get("image-options-dialog").handlers.cancel({ preventDefault() {} });
  editor.value = "![x](Home.attachments/a.png)";
  get("image-options-open").handlers.click();
  editor.readOnly = true;
  get("image-options-form").handlers.submit({ preventDefault() {} });
  assert.match(
    get("image-options-error").textContent,
    /Finish the current operation/,
  );
});

test("HTML export embeds images and retains caption text and width styles through the shared renderer", async () => {
  const { context } = harness();
  let root;
  const create = context.document.createElement;
  context.document.createElement = (tag) => {
    const node = create(tag);
    if (tag === "main") root = node;
    return node;
  };
  context.btoa = (binary) => Buffer.from(binary, "binary").toString("base64");
  vm.runInContext(
    fs.readFileSync(path.join(__dirname, "../static/export.js"), "utf8"),
    context,
  );
  const page = {
    id: "Home",
    revision: "r1",
    content: '![x](Home.attachments/a.png){width=small caption="学习"}',
  };
  context.fetch = async (route) =>
    route.startsWith("/api/attachment")
      ? {
          ok: true,
          headers: { get: () => "image/png" },
          arrayBuffer: async () => new Uint8Array([1, 2, 3]).buffer,
        }
      : {
          ok: true,
          json: async () => (route === "/api/state" ? { pages: [page] } : page),
        };
  const html = await vm
    .runInContext("WikiExport", context)
    .generate("page", "Home", new AbortController().signal);
  assert.equal(
    root.querySelectorAll("img")[0].src,
    "data:image/png;base64,AQID",
  );
  assert.equal(
    root
      .querySelectorAll("span")
      .find((node) => node.className === "image-caption").textContent,
    "学习",
  );
  assert.match(html, /\.image-small\{width:240px\}/);
});

test("notebook dashboard renders counts, saved shortcuts, due tasks and popular tags without changing editor", async () => {
  const { context, state, get, stored } = harness();
  stored.set(
    "leaf-navigation:/notebook",
    JSON.stringify({ pinned: ["Other"], recent: ["Home", "Other"] }),
  );
  const pages = [
    { id: "Home", tags: ["work", "学习"] },
    { id: "Other", tags: ["work"] },
  ];
  const tasks = [
    {
      id: "Other",
      text: "<img>Review 学习",
      line: 2,
      revision: "r2",
      done: false,
      due: "2000-01-01",
    },
    {
      id: "Home",
      text: "Done",
      line: 1,
      revision: "r1",
      done: true,
      due: "2000-01-01",
    },
    {
      id: "Home",
      text: "Undated",
      line: 3,
      revision: "r1",
      done: false,
      due: "",
    },
  ];
  context.api = async (route) =>
    route === "/api/state"
      ? { pages, data_dir: "/notebook", trash: [] }
      : route === "/api/tasks"
        ? { tasks }
        : {
            attachments: [
              { page: "Home", file: "one.png", missing: false },
              { page: "Other", file: "missing.png", missing: true },
            ],
          };
  await get("dashboard-open").handlers.click();
  assert.equal(get("dashboard-dialog").open, true);
  assert.equal(get("dashboard-pages-count").textContent, "2");
  assert.equal(get("dashboard-images-count").textContent, "1");
  assert.equal(get("dashboard-tasks-count").textContent, "2");
  assert.equal(texts(get("dashboard-pinned")), "Other");
  assert.equal(get("dashboard-tags").children[0].textContent, "#work (2)");
  assert.match(texts(get("dashboard-upcoming")), /Overdue.*Review 学习/);
  assert.equal(get("dashboard-upcoming").querySelectorAll("img").length, 0);
  assert.equal(get("editor").value, "Initial");
  assert.equal(state.page.id, "Home");
  get("dashboard-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(get("dashboard-dialog").open, false);
});

test("the dashboard lists broken links and can create pages", async () => {
  const { context, state, get } = harness();
  const broken = Array.from({ length: 12 }, (_, index) => ({
    target: "Gone" + index,
    sources: ["Home", "Other"],
  }));
  let failure;
  context.api = async (route) => {
    if (route === "/api/broken-links") {
      if (failure) throw failure;
      return { broken_links: broken };
    }
    return {
      pages: state.pages,
      tasks: [],
      attachments: [],
      data_dir: "/notebook",
    };
  };
  const list = get("dashboard-broken");
  await get("dashboard-open").handlers.click();
  assert.equal(get("dashboard-broken-count").textContent, "12");
  assert.equal(list.children.length, 11);
  assert.match(texts(list.children[0]), /Gone0.*Home.*Other/);
  list.children[10].handlers.click();
  assert.equal(list.children.length, 12);
  list.children[0].children[0].handlers.click();
  assert.equal(get("dashboard-dialog").open, false);
  assert.equal(get("prompt-value").value, "Gone0");
  get("prompt-dialog").close();
  failure = new Error("Disk error");
  await get("dashboard-open").handlers.click();
  assert.match(texts(list), /Disk error/);
  assert.equal(get("dashboard-pages-count").textContent, "2");
  failure = null;
  broken.length = 0;
  await get("dashboard-refresh").handlers.click();
  assert.match(texts(list), /No broken links/);
});

test("notebook dashboard handles empty and partial failures and ignores responses after closing", async () => {
  const { context, get } = harness();
  context.api = async (route) => {
    if (route === "/api/attachments")
      throw new Error("Unreadable image folder");
    return route === "/api/state"
      ? { pages: [], data_dir: "/notebook", trash: [] }
      : { tasks: [] };
  };
  await get("dashboard-open").handlers.click();
  assert.equal(get("dashboard-pages-count").textContent, "0");
  assert.equal(get("dashboard-tasks-count").textContent, "0");
  assert.equal(get("dashboard-images-count").textContent, "—");
  assert.match(
    get("dashboard-error").textContent,
    /Unreadable image folder.*Refresh/,
  );
  assert.match(texts(get("dashboard-pinned")), /No pinned/);
  assert.match(texts(get("dashboard-upcoming")), /No open tasks/);
  context.api = async (route) =>
    route === "/api/state"
      ? { pages: [{ id: 1 }], data_dir: "/notebook" }
      : route === "/api/tasks"
        ? { tasks: [{}] }
        : { attachments: [] };
  await get("dashboard-refresh").handlers.click();
  assert.match(get("dashboard-error").textContent, /Invalid page data/);
  assert.match(get("dashboard-error").textContent, /Invalid task data/);
  const pending = deferred();
  context.api = () => pending.promise;
  const loading = get("dashboard-refresh").handlers.click();
  get("dashboard-close").handlers.click();
  pending.resolve({
    pages: [],
    tasks: [],
    attachments: [],
    data_dir: "/notebook",
  });
  await loading;
  assert.equal(get("dashboard-dialog").open, false);
  assert.equal(get("dashboard-pages-count").textContent, "—");
});

test("notebook dashboard saves before opening, preserves failed drafts and navigates task sources with revision guards", async () => {
  const { context, state, get } = harness();
  state.dirty = true;
  get("editor").value = "Unsaved";
  context.api = async () => {
    throw new Error("Save failed");
  };
  await get("dashboard-open").handlers.click();
  assert.equal(get("dashboard-dialog").open, false);
  assert.equal(get("editor").value, "Unsaved");
  state.dirty = false;
  get("dashboard-dialog").showModal();
  context.api = async () => ({
    id: "Other",
    title: "Other",
    revision: "changed",
    content: "First\n- [ ] task",
  });
  const task = {
    id: "Other",
    text: "task",
    line: 2,
    revision: "r2",
    due: "2026-10-15",
    done: false,
  };
  await context.dashboardNavigate("Other", task);
  assert.equal(get("dashboard-dialog").open, true);
  assert.match(get("dashboard-error").textContent, /task page.*changed/);
  context.api = async () => ({
    id: "Other",
    title: "Other",
    revision: "r2",
    content: "First\n- [ ] task",
  });
  await context.dashboardNavigate("Other", task);
  assert.equal(get("dashboard-dialog").open, false);
  assert.equal(get("editor").selectionStart, 6);
  assert.equal(get("editor").selectionEnd, 16);
  assert.equal(get("editor").focused, true);
});

test("dashboard actions open capture, creation and tasks while tags filter sidebar and bounded lists stay safe", async () => {
  const { context, state, get, stored } = harness();
  const rows = Array.from({ length: 15 }, (_, index) => ({
    id: "Page" + index,
    tags: ["学习"],
    title: "Page" + index,
  }));
  stored.set(
    "leaf-navigation:/notebook",
    JSON.stringify({
      pinned: rows.map((row) => row.id),
      recent: rows.map((row) => row.id),
    }),
  );
  const tasks = rows.map((row, index) => ({
    id: row.id,
    text: "Task" + index,
    line: index + 1,
    revision: "r1",
    done: false,
    due: "2026-10-15",
  }));
  context.api = async (route) =>
    route === "/api/state"
      ? { pages: rows, data_dir: "/notebook" }
      : route === "/api/tasks"
        ? { tasks }
        : { attachments: [] };
  await get("dashboard-open").handlers.click();
  assert.equal(get("dashboard-pinned").children.length, 10);
  assert.equal(get("dashboard-recent").children.length, 10);
  assert.equal(get("dashboard-upcoming").children.length, 10);
  get("search").value = "old query";
  get("dashboard-tags").children[0].handlers.click();
  assert.equal(get("search").value, "");
  assert.equal(get("tag-filter").value, "学习");
  assert.equal(state.page.id, "Home");
  assert.equal(get("dashboard-dialog").open, false);
  await get("dashboard-open").handlers.click();
  get("dashboard-capture").handlers.click();
  assert.equal(get("capture-dialog").open, true);
  get("capture-dialog").close();
  await get("dashboard-open").handlers.click();
  get("dashboard-new").handlers.click();
  assert.equal(get("prompt-dialog").open, true);
  get("prompt-dialog").close();
  await get("dashboard-open").handlers.click();
  await get("dashboard-all-tasks").handlers.click();
  assert.equal(get("tasks-dialog").open, true);
});

test("dashboard Today opens a journal and pending navigation prevents accidental dismissal", async () => {
  const { context, get } = harness();
  let opened;
  get("dashboard-dialog").showModal();
  const pending = deferred();
  context.openJournalDate = async (key) => {
    opened = key;
    return pending.promise;
  };
  const opening = get("dashboard-today").handlers.click();
  get("dashboard-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(get("dashboard-dialog").open, true);
  assert.equal(get("dashboard-close").disabled, true);
  pending.resolve(true);
  await opening;
  assert.equal(opened, context.dateKey(new Date()));
  assert.equal(get("dashboard-dialog").open, false);
  get("dashboard-dialog").showModal();
  context.openJournalDate = async () => false;
  await get("dashboard-today").handlers.click();
  assert.match(get("dashboard-error").textContent, /Could not open today/);
});

test("safe preview renders empty, Unicode, code, tasks, links, images and hostile markup", () => {
  const { markdown } = harness();
  const pages = new Set(["Home", "Other"]);
  const navigation = [];
  const source =
    "# 学习\n<script>alert(1)</script>\n\n- [ ] A task\n- [x] Done\n\n[[Other|Go]] [[Missing]]\n" +
    "![image](Home.attachments/test.png)\n[evil](javascript:alert) **bold** *italic* `[[Literal]]`\n\n````js\n[[Code]]\n```\n[[Still code]]\n````";
  const frame = markdown.render(source, "Home", pages, (...args) =>
    navigation.push(args),
  );
  assert.equal(frame.querySelectorAll("script").length, 0);
  assert.match(texts(frame), /<script>alert\(1\)<\/script>/);
  assert.equal(
    frame.querySelectorAll("img")[0].src,
    "/api/attachment?page=Home&file=test.png",
  );
  const anchors = frame.querySelectorAll("a");
  assert.equal(anchors.length, 2);
  anchors[0].handlers.click({ preventDefault() {} });
  assert.equal(navigation[0][0], "Other");
  assert.equal(anchors[1].className, "missing");
  assert.equal(frame.querySelectorAll("input").length, 2);
  assert.equal(frame.querySelectorAll("pre").length, 1);
  assert.equal(markdown.render("", "Home", pages, () => {}).children.length, 0);
  assert.equal(
    markdown.resolve("Projects/Design", "./Tasks").id,
    "Projects/Tasks",
  );
  assert.equal(markdown.resolve("Home", "../escape"), null);
});
test("Markdown tables render alignment, inline formatting, links, and safe Unicode cells", () => {
  const { markdown } = harness();
  const navigation = [];
  const source =
    "| Name | Center | Count |\r\n| :--- | :---: | ---: |\r\n" +
    "| **学习** | [[Other|Go]] | 123 |\r\n" +
    "| <script>bad</script> | [bad](javascript:alert) | *fine* |\r\n\r\nAfter";
  const frame = markdown.render(source, "Home", new Set(["Other"]), (...args) =>
    navigation.push(args),
  );
  assert.equal(frame.querySelectorAll("table").length, 1);
  assert.equal(frame.querySelectorAll("thead").length, 1);
  assert.equal(frame.querySelectorAll("tbody").length, 1);
  const headers = frame.querySelectorAll("th");
  assert.deepEqual(
    headers.map((node) => node.className),
    ["align-left", "align-center", "align-right"],
  );
  assert.ok(headers.every((node) => node.scope === "col"));
  assert.equal(frame.querySelectorAll("td").length, 6);
  assert.equal(texts(frame.querySelectorAll("strong")[0]), "学习");
  frame.querySelectorAll("a")[0].handlers.click({ preventDefault() {} });
  assert.equal(navigation[0][0], "Other");
  assert.equal(frame.querySelectorAll("script").length, 0);
  assert.match(texts(frame), /<script>bad<\/script>/);
  assert.equal(frame.querySelectorAll("a").length, 1);
  assert.equal(
    frame.querySelectorAll("p").at(-1).children.at(-1).textContent,
    "After",
  );
});

test("Markdown table rows handle optional borders, escaped pipes, code spans, and uneven widths", () => {
  const { markdown } = harness();
  const source =
    "A | B | C\n--- | --- | ---\n" +
    "a\\|b | `x|y` | ``x`|y``\n" +
    "| short | |\n| one | two | three | ignored |\n\n| Only |\n| --- |";
  const frame = markdown.render(source, "Home", new Set(), () => {});
  assert.equal(frame.querySelectorAll("table").length, 2);
  const cells = frame.querySelectorAll("td");
  assert.equal(texts(cells[0]), "a|b");
  assert.equal(frame.querySelectorAll("code")[0].textContent, "x|y");
  assert.equal(frame.querySelectorAll("code")[1].textContent, "x`|y");
  assert.equal(cells.length, 9);
  assert.equal(texts(cells[4]), "");
  assert.equal(texts(cells[5]), "");
  assert.doesNotMatch(texts(frame), /ignored/);
});

test("HTML export renders tables through the shared renderer and includes alignment and overflow styles", async () => {
  const { context } = harness();
  let root;
  const create = context.document.createElement;
  context.document.createElement = (tag) => {
    const node = create(tag);
    if (tag === "main") root = node;
    return node;
  };
  vm.runInContext(
    fs.readFileSync(path.join(__dirname, "../static/export.js"), "utf8"),
    context,
  );
  const exporter = vm.runInContext("WikiExport", context);
  const page = {
    id: "Home",
    revision: "r1",
    content: "| Name | Count |\n| :--- | ---: |\n| 学习 | 123 |",
  };
  context.fetch = async (route) => ({
    ok: true,
    json: async () => (route === "/api/state" ? { pages: [page] } : page),
  });
  const html = await exporter.generate(
    "page",
    "Home",
    new AbortController().signal,
  );
  assert.equal(root.querySelectorAll("table").length, 1);
  assert.deepEqual(root.querySelectorAll("td").map(texts), ["学习", "123"]);
  assert.match(html, /\.align-right\{text-align:right\}/);
  assert.match(html, /\.markdown-table\{[^}]*overflow-x:auto/);
});

test("Markdown table recognition rejects malformed dividers and preserves code and block boundaries", () => {
  const { markdown } = harness();
  for (const source of [
    "A | B\n-- | ---",
    "A | B\n--- | --- | ---",
    "A | B\n--- | nope",
    "",
    "plain",
  ]) {
    assert.equal(
      markdown
        .render(source, "Home", new Set(), () => {})
        .querySelectorAll("table").length,
      0,
    );
  }
  const frame = markdown.render(
    "```\nA | B\n--- | ---\n```\n\n    A | B\n    --- | ---\n\n" +
      "A | B\n--- | ---\n# Heading | text\n- List | item\n> Quote | text",
    "Home",
    new Set(),
    () => {},
  );
  assert.equal(frame.querySelectorAll("table").length, 1);
  assert.equal(frame.querySelectorAll("pre").length, 2);
  assert.equal(frame.querySelectorAll("h1").length, 1);
  assert.equal(frame.querySelectorAll("li").length, 1);
  assert.equal(frame.querySelectorAll("blockquote").length, 1);
});

test("journal periods cover Monday weeks, year transitions, leap months, and short months", () => {
  const { context } = harness();
  const period = (key, mode) =>
    Array.from(context.journalPeriod(new Date(key + "T12:00:00"), mode));
  assert.deepEqual(period("2026-10-18", "week"), [
    "2026-10-12",
    "2026-10-13",
    "2026-10-14",
    "2026-10-15",
    "2026-10-16",
    "2026-10-17",
    "2026-10-18",
  ]);
  const cross = period("2026-01-01", "week");
  assert.equal(cross[0], "2025-12-29");
  assert.equal(cross[6], "2026-01-04");
  assert.equal(period("2024-02-15", "month").length, 29);
  assert.equal(period("2025-02-15", "month").length, 28);
  assert.equal(period("2026-04-30", "month").length, 30);
  assert.equal(period("2026-01-31", "month").length, 31);
});

test("journal overview renders empty days, safe Unicode entries, excerpts, and read-only tasks without writes", async () => {
  const { context, state, get } = harness();
  state.journalDate = "2026-10-13";
  const id = "Journal/2026/10/2026-10-13";
  state.pages.push({ id, revision: "r1" });
  const calls = [];
  context.api = async (route, body) => {
    assert.equal(body, undefined);
    calls.push(route);
    return {
      id,
      content:
        "# 学习\n<script>bad</script>\n\n- [ ] Review\n\n" +
        "long ".repeat(900),
    };
  };
  await get("journal-overview-open").handlers.click();
  const entries = get("journal-overview-entries");
  assert.equal(get("journal-overview-dialog").open, true);
  assert.equal(entries.children.length, 7);
  assert.match(texts(entries.children[0]), /No entry yet/);
  assert.match(texts(entries), /学习/);
  assert.match(texts(entries), /First 4,000 characters/);
  assert.equal(entries.querySelectorAll("script").length, 0);
  assert.equal(entries.querySelectorAll("input")[0].disabled, true);
  assert.deepEqual(calls, ["/api/page?id=" + encodeURIComponent(id)]);
  assert.match(
    get("journal-overview-status").textContent,
    /1 entries · 6 empty days/,
  );
  assert.equal(state.page.id, "Home");
  assert.equal(get("editor").value, "Initial");
  get("journal-overview-close").handlers.click();
  assert.equal(get("journal-overview-dialog").open, false);
  assert.equal(state.page.id, "Home");
});

test("journal overview mode and navigation handle month ends, Today, and empty periods", async () => {
  const { context, state, get } = harness();
  state.journalDate = "2026-01-31";
  await context.openJournalOverview();
  get("journal-overview-mode").value = "month";
  await get("journal-overview-mode").handlers.change();
  assert.equal(get("journal-overview-entries").children.length, 31);
  await get("journal-overview-next").handlers.click();
  assert.match(
    get("journal-overview-range").textContent,
    /2026-02-01 – 2026-02-28/,
  );
  assert.equal(get("journal-overview-entries").children.length, 28);
  await get("journal-overview-prev").handlers.click();
  assert.match(
    get("journal-overview-range").textContent,
    /2026-01-01 – 2026-01-31/,
  );
  await get("journal-overview-today").handlers.click();
  assert.match(
    get("journal-overview-range").textContent,
    new RegExp(context.dateKey(new Date()).slice(0, 7)),
  );
  assert.equal(state.journalDate, "2026-01-31");
  get("journal-overview-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(get("journal-overview-dialog").open, false);
});

test("journal overview blocks on save failure and creates missing entries only when their date is opened", async () => {
  const { context, state, get } = harness();
  state.dirty = true;
  get("editor").value = "Unsaved";
  context.api = async () => {
    throw new Error("Cannot save");
  };
  await context.openJournalOverview();
  assert.equal(get("journal-overview-dialog").open, false);
  assert.equal(get("editor").value, "Unsaved");
  state.dirty = false;
  state.journalDate = "2026-10-13";
  await context.openJournalOverview();
  const id = "Journal/2026/10/2026-10-12";
  const calls = [];
  context.api = async (route, body) => {
    calls.push(route);
    if (body) {
      state.pages.push({ id: body.id, revision: "r2" });
      return {};
    }
    return { id, title: "Monday", content: "# Monday", revision: "r2" };
  };
  await get("journal-overview-entries")
    .children[0].querySelectorAll("button")[0]
    .handlers.click();
  assert.equal(calls[0], "/api/page");
  assert.equal(state.page.id, id);
  assert.equal(get("journal-overview-dialog").open, false);
});

test("journal overview ignores stale or closed responses and displays actionable entry and refresh errors", async () => {
  const { context, state, get } = harness();
  state.journalDate = "2026-10-13";
  const id = "Journal/2026/10/2026-10-13";
  state.pages.push({ id });
  const pending = deferred();
  context.api = () => pending.promise;
  const opening = context.openJournalOverview();
  await Promise.resolve();
  await Promise.resolve();
  await Promise.resolve();
  get("journal-overview-next").handlers.click();
  await Promise.resolve();
  await Promise.resolve();
  pending.resolve({ content: "# Stale response" });
  await opening;
  assert.doesNotMatch(texts(get("journal-overview-entries")), /Stale response/);
  get("journal-overview-prev").handlers.click();
  await Promise.resolve();
  await Promise.resolve();
  context.api = async () => {
    throw new Error("Unreadable file");
  };
  await context.loadJournalOverview();
  assert.match(
    texts(get("journal-overview-entries")),
    /Could not load Journal\/2026\/10\/2026-10-13.*Unreadable file.*Refresh/,
  );
  assert.match(get("journal-overview-status").textContent, /1 failed to load/);
  const late = deferred();
  context.api = () => late.promise;
  const loading = context.loadJournalOverview();
  await Promise.resolve();
  get("journal-overview-close").handlers.click();
  late.resolve({ content: "Late text" });
  await loading;
  assert.doesNotMatch(texts(get("journal-overview-entries")), /Late text/);
  context.refresh = async () => {
    throw new Error("Notebook unavailable");
  };
  get("journal-overview-dialog").showModal();
  await context.loadJournalOverview();
  assert.match(
    get("journal-overview-error").textContent,
    /Notebook unavailable.*Refresh/,
  );
});

test("journal overview retains editor and dialog on failed date navigation and blocks closing during navigation", async () => {
  const { context, state, get } = harness();
  state.journalDate = "2026-10-13";
  await context.openJournalOverview();
  const pending = deferred();
  context.api = () => pending.promise;
  const opening = get("journal-overview-entries")
    .children[0].querySelectorAll("button")[0]
    .handlers.click();
  await Promise.resolve();
  await Promise.resolve();
  get("journal-overview-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(get("journal-overview-dialog").open, true);
  pending.reject(new Error("Write denied"));
  await opening;
  assert.match(get("journal-overview-error").textContent, /Write denied/);
  assert.equal(state.page.id, "Home");
  assert.equal(get("editor").value, "Initial");
  get("journal-overview-close").handlers.click();
  assert.equal(get("journal-overview-dialog").open, false);
});

test("journal calendar marks existing dates and navigates across month boundaries", () => {
  const { context, state, get } = harness();
  state.journalMonth = new Date(2026, 9, 1);
  state.journalDate = "2026-10-11";
  state.pages.push({ id: "Journal/2026/10/2026-10-03", title: "2026-10-03" });
  context.renderJournal();
  assert.equal(get("journal-month-name").textContent, "October 2026");
  assert.equal(get("journal-days").children.length, 42);
  const entry = get("journal-days").children.find(
    (node) => node.dataset.date === "2026-10-03",
  );
  assert.equal(entry.classList.contains("has-entry"), true);
  assert.equal(
    get("journal-days")
      .children.find((node) => node.dataset.date === "2026-10-11")
      .classList.contains("selected"),
    true,
  );
  get("journal-prev").handlers.click();
  assert.equal(get("journal-month-name").textContent, "September 2026");
  get("journal-prev").handlers.click();
  assert.equal(get("journal-month-name").textContent, "August 2026");
  get("journal-next").handlers.click();
  get("journal-next").handlers.click();
  assert.equal(get("journal-month-name").textContent, "October 2026");
});
test("selecting an empty journal date creates and opens a Markdown page", async () => {
  const { context, state, get } = harness();
  const id = "Journal/2026/10/2026-10-11";
  let created;
  state.journalMonth = new Date(2026, 9, 1);
  context.renderJournal();
  context.api = async (route, payload) => {
    if (route === "/api/page" && payload) {
      created = payload;
      return { id, revision: "r2" };
    }
    if (route.startsWith("/api/page?id="))
      return {
        id,
        title: "2026-10-11",
        content: "# 2026-10-11\n\n",
        revision: "r2",
        backlinks: [],
      };
    throw new Error("Unexpected request: " + route);
  };
  context.refresh = async () => {
    state.pages.push({ id, title: "2026-10-11", revision: "r2" });
  };
  const day = get("journal-days").children.find(
    (node) => node.dataset.date === "2026-10-11",
  );
  assert.equal(await day.handlers.click(), true);
  assert.equal(created.id, id);
  assert.equal(created.content, "# 2026-10-11 Sunday\n\n");
  assert.equal(state.page.id, id);
  assert.equal(get("title").textContent, "2026-10-11");
  assert.equal(await context.openJournalDate("2026-02-30"), false);
});
test("opening an older default journal heading adds weekday and keeps its entry", async () => {
  const { context, state } = harness();
  const id = "Journal/2026/10/2026-10-11";
  let content = "# 2026-10-11\n\nMeeting notes\n",
    revision = "r1",
    saved;
  state.pages.push({ id, title: "2026-10-11", revision });
  context.api = async (route, payload) => {
    if (route === "/api/page" && payload) {
      saved = payload.content;
      content = saved;
      revision = "r2";
      return { id, revision };
    }
    if (route.startsWith("/api/page?id=")) {
      return { id, title: "2026-10-11", content, revision, backlinks: [] };
    }
    throw new Error("Unexpected request: " + route);
  };
  context.refresh = async () => {};
  assert.equal(await context.openJournalDate("2026-10-11"), true);
  assert.equal(saved, "# 2026-10-11 Sunday\n\nMeeting notes\n");
  assert.equal(state.page.content, saved);
});
test("actual input and Ctrl S handlers preserve edits typed while a save is pending", async () => {
  const { context, state, get, events } = harness();
  const pending = deferred(),
    writes = [];
  context.api = async (route, payload) => {
    writes.push(payload);
    return pending.promise;
  };
  get("editor").value = "Submitted";
  get("editor").handlers.input();
  let prevented = false;
  events.keydown({
    ctrlKey: true,
    key: "s",
    preventDefault() {
      prevented = true;
    },
  });
  assert.equal(prevented, true);
  assert.equal(writes[0].revision, "r1");
  get("editor").value = "Newer edits";
  get("editor").handlers.input();
  pending.resolve({ revision: "r3" });
  await state.saving;
  assert.equal(state.page.revision, "r3");
  assert.equal(state.page.content, "Submitted");
  assert.equal(get("editor").value, "Newer edits");
  assert.equal(state.dirty, true);
  context.api = async () => ({ revision: "r4" });
  await context.save();
  assert.equal(state.dirty, false);
  assert.equal(get("save-status").textContent, "✓ Saved");
});
test("failed saves and revision conflicts preserve drafts and block navigation", async () => {
  const { context, state, get, stored } = harness();
  get("editor").value = "My draft";
  get("editor").handlers.input();
  context.api = async () => {
    throw new Error("Disk failure");
  };
  assert.equal(await context.save(), false);
  assert.equal(state.dirty, true);
  assert.ok(stored.size);
  assert.equal(get("editor").value, "My draft");
  context.api = async () => {
    const error = new Error("External change");
    error.status = 409;
    throw error;
  };
  await context.save();
  assert.equal(state.blocked, true);
  assert.equal(get("conflict").hidden, false);
  assert.equal(await context.openPage("Other"), false);
  assert.equal(state.page.id, "Home");
});
test("page transitions restore drafts and render editor, preview, tree and backlinks", async () => {
  const { context, state, get, stored } = harness();
  context.api = async () => ({
    id: "Other",
    title: "Other",
    content: "# Other",
    revision: "r2",
    backlinks: [{ id: "Home" }],
  });
  stored.set(
    "leaf-draft:/notebook:Other",
    JSON.stringify({ content: "Recovered draft", revision: "r2" }),
  );
  assert.equal(await context.openPage("Other"), true);
  assert.equal(get("editor").value, "Recovered draft");
  assert.equal(state.dirty, true);
  assert.equal(get("backlink-count").textContent, 1);
  assert.match(texts(get("backlinks")), /Home/);
  context.setMode("preview");
  assert.equal(get("panes").className, "preview");
  context.innerWidth = 320;
  context.setMode("split");
  assert.equal(get("panes").className, "edit");
  context.renderTree([]);
  assert.match(texts(get("tree")), /No pages/);
  state.dirty = false;
  context.ask("create", "Missing");
  assert.equal(get("prompt-dialog").open, true);
  context.ask("rename", "Other");
  assert.equal(get("prompt-title").textContent, "Rename this page");
});
test("actual paste event uploads a clipboard file and saves the inserted image Markdown", async () => {
  const { context, state, get } = harness();
  const file = { type: "image/png", size: 30 };
  const writes = [];
  context.fetch = async (route, options) => {
    assert.equal(options.body, file);
    return {
      ok: true,
      json: async () => ({ markdown: "![Image](Home.attachments/image.png)" }),
    };
  };
  context.api = async (_, payload) => {
    writes.push(payload);
    return { revision: "r5" };
  };
  get("editor").selectionStart = get("editor").selectionEnd = 7;
  let prevented = false,
    uploading;
  const original = context.uploadImages;
  context.uploadImages = (files) => {
    uploading = original(files);
    return uploading;
  };
  get("editor").handlers.paste({
    preventDefault() {
      prevented = true;
    },
    clipboardData: {
      items: [{ kind: "file", type: "image/png", getAsFile: () => file }],
    },
  });
  await uploading;
  assert.equal(prevented, true);
  assert.equal(writes.length, 1);
  assert.match(writes[0].content, /Home.attachments\/image.png/);
  assert.equal(state.dirty, false);
  assert.equal(state.uploading, false);
});

test("trash entries are deleted forever only after confirmation", async () => {
  const { context, state, get } = harness();
  state.trash = [
    { id: "One", token: "a1" },
    { id: "Two", token: "b2" },
    { id: "Three", token: "c3" },
  ];
  const calls = [];
  let failure;
  context.api = async (route, body) => {
    if (failure) throw failure;
    calls.push([route, [...body.tokens]]);
    state.trash = state.trash.filter((e) => !body.tokens.includes(e.token));
    return { deleted: body.tokens.length };
  };
  let answer = false;
  let question = "";
  context.confirm = (text) => {
    question = text;
    return answer;
  };
  const rows = get("trashed-pages");
  await get("trash-list").handlers.click();
  await rows.children[0].children[2].handlers.click();
  assert.match(question, /One.*cannot be undone/s);
  assert.equal(calls.length, 0);
  answer = true;
  await rows.children[0].children[2].handlers.click();
  assert.deepEqual(calls, [["/api/trash/delete", ["a1"]]]);
  assert.equal(rows.children.length, 2);
  failure = new Error("Read-only disk");
  await get("trash-empty").handlers.click();
  assert.match(get("trash-error").textContent, /Read-only disk/);
  assert.equal(rows.children.length, 2);
  failure = null;
  await get("trash-empty").handlers.click();
  assert.match(question, /2 pages/);
  assert.deepEqual(calls[1], ["/api/trash/delete", ["b2", "c3"]]);
  assert.equal(rows.textContent, "Trash is empty.");
  assert.equal(get("trash-empty").hidden, true);
  assert.equal(get("trash-error").textContent, "");
});

test("trash dialogs, missing-page prompts and long tree names render through actual handlers", async () => {
  const { context, state, get, events } = harness();
  state.trash = [];
  await get("trash-list").handlers.click();
  assert.equal(get("trash-dialog").open, true);
  assert.equal(get("trashed-pages").textContent, "Trash is empty.");
  get("trash-close").handlers.click();
  assert.equal(get("trash-dialog").open, false);
  state.trash = [{ id: "学习/".repeat(12) + "Long page", token: "abc" }];
  await get("trash-list").handlers.click();
  assert.equal(get("trashed-pages").children.length, 1);
  await context.openPage("Missing");
  assert.equal(get("prompt-value").value, "Missing");
  get("prompt-cancel").handlers.click();
  assert.equal(get("prompt-dialog").open, false);
  context.renderTree([
    { id: "Folder/" + "长".repeat(70), title: "长".repeat(70) },
  ]);
  assert.match(texts(get("tree")), /长/);
  events.keydown({ ctrlKey: true, key: "k", preventDefault() {} });
  assert.equal(get("search").focused, true);
});

test("external revisions preserve editor text and stale search results cannot replace newer matches", async () => {
  const { context, state, get, timers } = harness();
  context.api = async (route) => {
    assert.equal(route, "/api/revision?id=Home");
    return { id: "Home", revision: "external" };
  };
  state.dirty = true;
  await context.checkExternal();
  assert.equal(state.blocked, true);
  assert.equal(get("editor").value, "Initial");
  const first = deferred(),
    second = deferred();
  let requests = 0;
  context.api = async () => (++requests === 1 ? first : second).promise;
  get("search").value = "old";
  get("search").handlers.input();
  const oldLoad = [...timers.values()].at(-1)();
  get("search").value = "new";
  get("search").handlers.input();
  const newLoad = [...timers.values()].at(-1)();
  second.resolve({ pages: [{ id: "New", title: "New" }] });
  await newLoad;
  first.resolve({ pages: [{ id: "Old", title: "Old" }] });
  await oldLoad;
  assert.match(texts(get("tree")), /New/);
  assert.doesNotMatch(texts(get("tree")), /Old/);
});

test("an external-change poll cannot flag a save that completed while the poll was pending", async () => {
  const { context, state, get } = harness();
  const pending = deferred();
  context.api = async (route) =>
    route === "/api/revision?id=Home"
      ? pending.promise
      : { revision: "new-save" };
  get("conflict").hidden = true;
  const polling = context.checkExternal();
  get("editor").value = "New content";
  get("editor").handlers.input();
  await context.save();
  state.pages[0] = { id: "Home", title: "Home", revision: "r1" };
  pending.resolve({ id: "Home", revision: "external" });
  await polling;
  assert.equal(state.blocked, false);
  assert.equal(get("conflict").hidden, true);
  assert.equal(get("save-status").textContent, "✓ Saved");
});

test("a clean page changed on disk reloads and keeps the cursor", async () => {
  const { context, state, get } = harness();
  let edit = () => {};
  context.api = async (route) => {
    if (route.startsWith("/api/revision")) return { revision: "disk" };
    edit();
    return { revision: "disk", content: "From disk", backlinks: [] };
  };
  get("conflict").hidden = true;
  get("editor").setSelectionRange(3, 5);
  await context.checkExternal();
  assert.equal(get("editor").value, "From disk");
  assert.equal(get("editor").selectionStart, 3);
  assert.equal(state.page.revision, "disk");
  assert.equal(state.blocked, false);
  assert.equal(get("conflict").hidden, true);
  assert.equal(get("save-status").textContent, "✓ Updated from disk");
  state.page.revision = "older";
  edit = () => {
    state.dirty = true;
    get("editor").value = "Typed meanwhile";
  };
  await context.checkExternal();
  assert.equal(get("editor").value, "Typed meanwhile");
  assert.equal(state.blocked, true);
});

test("an idle external check reads only the open page revision and never rebuilds the notebook", async () => {
  const { context, state, get } = harness();
  const calls = [];
  let refreshed = 0;
  context.api = async (route) => {
    calls.push(route);
    return { id: "Home", revision: "r1" };
  };
  context.refresh = async () => {
    refreshed++;
  };
  await context.checkExternal();
  assert.deepEqual(calls, ["/api/revision?id=Home"]);
  assert.equal(refreshed, 0);
  assert.equal(state.blocked, false);
  assert.equal(get("conflict").hidden, false);
});

test("a removed page is reported as an external conflict without reloading notebook state", async () => {
  const { context, state, get } = harness();
  let refreshed = 0;
  context.api = async () => {
    const error = new Error("Page not found.");
    error.status = 404;
    throw error;
  };
  context.refresh = async () => {
    refreshed++;
  };
  await context.checkExternal();
  assert.equal(state.blocked, true);
  assert.equal(get("conflict").hidden, false);
  assert.equal(refreshed, 0);
  assert.equal(get("save-status").textContent, "File removed · Reload needed");
});

test("search renders matching snippets and highlights query terms", async () => {
  const { context, get, timers } = harness();
  let requestedRoute;
  context.api = async (route) => {
    requestedRoute = route;
    return {
      pages: [
        {
          id: "Projects/Roadmap",
          title: "Roadmap",
          snippet: "… quarterly budget allocations …",
        },
      ],
      terms: ["budget"],
    };
  };
  get("search").value = "tag:work path:Projects budget";
  get("search").handlers.input();
  const searchPromise = [...timers.values()].at(-1)();
  await searchPromise;
  assert.equal(
    requestedRoute,
    "/api/state?q=" + encodeURIComponent("tag:work path:Projects budget"),
  );
  const results = get("tree").children;
  assert.equal(results.length, 1);
  assert.equal(results[0].className.includes("tree-search-item"), true);
  assert.match(texts(results[0]), /Roadmap/);
  assert.match(texts(results[0]), /Projects \/ Roadmap/);
  assert.match(texts(results[0]), /quarterly budget allocations/);
  const marks = results[0].querySelectorAll("mark");
  assert.equal(marks.length >= 1, true);
  assert.equal(marks[0].textContent, "budget");
});

test("page outline extracts headings, navigates editor lines and updates on live input", async () => {
  const { context, state, get, markdown } = harness();
  const sample =
    "# Project Title\n\nIntro text\n\n```js\n# Not a heading\n```\n\n## Architecture\n\nDesign notes\n\n### Data Flow\n\nFlow details\n\n## Deployment";
  const headings = markdown.headings(sample);
  assert.equal(headings.length, 4);
  assert.equal(headings[0].text, "Project Title");
  assert.equal(headings[0].level, 1);
  assert.equal(headings[0].line, 1);
  assert.equal(headings[0].id, "heading-project-title");
  assert.equal(headings[1].text, "Architecture");
  assert.equal(headings[1].level, 2);
  assert.equal(headings[1].line, 9);
  assert.equal(headings[2].text, "Data Flow");
  assert.equal(headings[2].level, 3);
  assert.equal(headings[2].line, 13);
  assert.equal(headings[3].text, "Deployment");
  assert.equal(headings[3].level, 2);
  assert.equal(headings[3].line, 17);

  // Test UI interactions
  state.page = { id: "Doc", title: "Doc", content: sample, revision: "r1" };
  get("editor").value = sample;
  assert.equal(get("outline-panel").hidden, true);

  // Toggle outline open
  get("outline-toggle").handlers.click();
  assert.equal(get("outline-panel").hidden, false);
  assert.equal(get("page").classList.contains("outline-visible"), true);
  assert.match(get("outline-status").textContent, /4 headings/);
  const items = get("outline-list").children;
  assert.equal(items.length, 4);
  assert.equal(items[1].textContent, "Architecture");
  assert.equal(items[1].className.includes("outline-level-2"), true);

  // Jump to heading "Architecture" (line 9)
  items[1].handlers.click();
  const updatedItems = get("outline-list").children;
  assert.equal(updatedItems[1].className.includes("active"), true);
  assert.equal(get("editor").focused, true);
  const lines = sample.split("\n");
  const expectedStart = lines
    .slice(0, 8)
    .reduce((sum, line) => sum + line.length + 1, 0);
  assert.equal(get("editor").selectionStart, expectedStart);
  assert.equal(
    get("editor").selectionEnd,
    expectedStart + "## Architecture".length,
  );

  // Live input updates outline
  get("editor").value = "# Solitary Heading\n\nBody only";
  get("editor").handlers.input();
  assert.match(get("outline-status").textContent, /1 heading/);
  assert.equal(get("outline-list").children.length, 1);
  assert.equal(get("outline-list").children[0].textContent, "Solitary Heading");

  // Empty headings fallback
  get("editor").value = "Just plain paragraphs without headings";
  get("editor").handlers.input();
  assert.match(get("outline-status").textContent, /No headings/);
  assert.equal(get("outline-list").children.length, 0);

  // Toggle outline close
  get("outline-close").handlers.click();
  assert.equal(get("outline-panel").hidden, true);
  assert.equal(get("page").classList.contains("outline-visible"), false);
});

test("random Bible verse dialog fetches verse, handles errors, and inserts formatted Markdown blockquote", async () => {
  const { context, state, get } = harness();
  let requestedUrl = "";
  context.fetch = async (url) => {
    requestedUrl = url;
    return {
      ok: true,
      json: async () => ({
        translation: { identifier: "web", name: "World English Bible" },
        random_verse: {
          book: "John",
          chapter: 3,
          verse: 16,
          text: "For God so loved the world...",
        },
      }),
    };
  };

  state.page = {
    id: "Home",
    title: "Home",
    content: "Pre-existing text.",
    revision: "r1",
  };
  get("editor").value = "Pre-existing text.";
  get("editor").selectionStart = get("editor").value.length;
  get("editor").selectionEnd = get("editor").value.length;

  // Open Verse dialog
  get("verse-open").handlers.click();
  assert.equal(get("verse-dialog").open, true);
  await context.fetchVerse();
  assert.equal(requestedUrl, "https://bible-api.com/data/web/random");
  assert.match(get("verse-text").textContent, /For God so loved the world/);
  assert.match(get("verse-ref").textContent, /John 3:16 \(WEB\)/);

  // Insert verse into note
  get("verse-insert").handlers.click();
  assert.equal(get("verse-dialog").open, false);
  assert.equal(state.dirty, true);
  assert.match(get("editor").value, /> For God so loved the world\.\.\./);
  assert.match(get("editor").value, /> — \*\*John 3:16 \(WEB\)\*\*/);

  // Error handling test
  context.fetch = async () => {
    throw new Error("Network unreachable");
  };
  get("verse-open").handlers.click();
  await context.fetchVerse();
  assert.match(get("verse-text").textContent, /Could not load verse/);
  assert.match(get("verse-status").textContent, /Network unreachable/);
  assert.equal(get("verse-insert").disabled, true);
  get("verse-close").handlers.click();
  assert.equal(get("verse-dialog").open, false);
});

test("interactive task checkboxes in preview toggle status, update editor markdown, and trigger autosave", () => {
  const { context, state, get, timers } = harness();
  state.page = {
    id: "Tasks",
    title: "Tasks",
    content: "# My Tasks\n- [ ] First item\n- [x] Second item\n",
    revision: "r1",
  };
  get("editor").value = state.page.content;
  context.preview();

  const checkboxes = get("preview").querySelectorAll("input");
  assert.equal(checkboxes.length, 2);
  assert.equal(checkboxes[0].checked, false);
  assert.equal(checkboxes[1].checked, true);

  // Toggle first task from [ ] to [x]
  checkboxes[0].checked = true;
  checkboxes[0].handlers.change();

  assert.equal(
    get("editor").value,
    "# My Tasks\n- [x] First item\n- [x] Second item\n",
  );
  assert.equal(state.dirty, true);
  assert.equal(timers.size > 0, true);

  // Toggle second task from [x] to [ ]
  const updatedCheckboxes = get("preview").querySelectorAll("input");
  assert.equal(updatedCheckboxes[1].checked, true);
  updatedCheckboxes[1].checked = false;
  updatedCheckboxes[1].handlers.change();

  assert.equal(
    get("editor").value,
    "# My Tasks\n- [x] First item\n- [ ] Second item\n",
  );
  assert.equal(state.dirty, true);
});

test("task checkbox click is ignored when editor is read-only, loading, uploading, or blocked", () => {
  const { context, state, get } = harness();
  state.page = {
    id: "Tasks",
    title: "Tasks",
    content: "- [ ] Guarded task\n",
    revision: "r1",
  };
  get("editor").value = state.page.content;
  context.preview();

  const check = get("preview").querySelectorAll("input")[0];
  assert.equal(check.checked, false);

  // Read-only guard
  get("editor").readOnly = true;
  check.checked = true;
  check.handlers.change();
  assert.equal(get("editor").value, "- [ ] Guarded task\n");

  // Loading guard
  get("editor").readOnly = false;
  state.loading = true;
  check.checked = true;
  check.handlers.change();
  assert.equal(get("editor").value, "- [ ] Guarded task\n");

  // Blocked guard
  state.loading = false;
  state.blocked = true;
  check.checked = true;
  check.handlers.change();
  assert.equal(get("editor").value, "- [ ] Guarded task\n");
});

test("keyboard shortcuts modal opens via ? key and button, closes on Esc or close button, and ignores typing in inputs", () => {
  const { context, get, events } = harness();
  assert.equal(get("shortcuts-dialog").open, false);

  // Button click opens dialog
  get("shortcuts-open").handlers.click();
  assert.equal(get("shortcuts-dialog").open, true);

  // Close button closes dialog
  get("shortcuts-close").handlers.click();
  assert.equal(get("shortcuts-dialog").open, false);

  // Key ? opens shortcuts dialog when not typing
  let prevented = false;
  events.keydown({
    key: "?",
    preventDefault() {
      prevented = true;
    },
  });
  assert.equal(prevented, true);
  assert.equal(get("shortcuts-dialog").open, true);

  // Cancel closes shortcuts dialog
  get("shortcuts-dialog").handlers.cancel({ preventDefault() {} });
  assert.equal(get("shortcuts-dialog").open, false);

  // Key ? is ignored when document.activeElement is an INPUT
  const input = get("search");
  input.tagName = "INPUT";
  context.document.activeElement = input;
  prevented = false;
  events.keydown({
    key: "?",
    preventDefault() {
      prevented = true;
    },
  });
  assert.equal(prevented, false);
  assert.equal(get("shortcuts-dialog").open, false);
});

test("GitHub-style alert callouts render all 5 types with accessible titles, custom headings, and paragraphs", () => {
  const { markdown } = harness();
  const pages = new Set(["Home"]);

  // Test all 5 alert types: NOTE, TIP, IMPORTANT, WARNING, CAUTION
  for (const kind of ["NOTE", "TIP", "IMPORTANT", "WARNING", "CAUTION"]) {
    const source = `> [!${kind}]\n> Content for ${kind} with **bold** text.`;
    const frame = markdown.render(source, "Home", pages, () => {});
    const alert = frame
      .querySelectorAll("div")
      .find((d) => d.className?.includes("markdown-alert"));
    assert.ok(alert, `Alert div rendered for ${kind}`);
    assert.equal(
      alert.className,
      `markdown-alert markdown-alert-${kind.toLowerCase()}`,
    );
    assert.equal(alert.getAttribute("role"), "region");
    assert.equal(
      alert.getAttribute("aria-label").toLowerCase(),
      kind.toLowerCase(),
    );
    const titleP = alert.querySelectorAll("p")[0];
    assert.equal(titleP.className, "markdown-alert-title");
    assert.equal(
      titleP.querySelectorAll("span")[0].className,
      "markdown-alert-icon",
    );
    assert.match(texts(alert), new RegExp(`Content for ${kind}`));
  }

  // Custom alert title
  const customSource =
    "> [!NOTE] Custom Alert Header\n> First line\n>\n> Second paragraph with [[Home]] link.";
  const customFrame = markdown.render(customSource, "Home", pages, () => {});
  const customAlert = customFrame
    .querySelectorAll("div")
    .find((d) => d.className?.includes("markdown-alert"));
  assert.equal(customAlert.getAttribute("aria-label"), "Custom Alert Header");
  assert.match(
    texts(customAlert.querySelectorAll("p")[0]),
    /Custom Alert Header/,
  );
  assert.equal(customAlert.querySelectorAll("p").length, 3);
  assert.equal(customAlert.querySelectorAll("a").length, 1);

  // Single line alert without separate newline
  const singleSource = "> [!TIP] Single line quick tip";
  const singleFrame = markdown.render(singleSource, "Home", pages, () => {});
  const singleAlert = singleFrame
    .querySelectorAll("div")
    .find((d) => d.className?.includes("markdown-alert"));
  assert.equal(singleAlert.className, "markdown-alert markdown-alert-tip");
  assert.match(texts(singleAlert), /Single line quick tip/);

  // Standard blockquotes (not starting with [!TYPE]) still render as
  // <blockquote>
  const bqSource = "> A standard quote\n> with two lines.";
  const bqFrame = markdown.render(bqSource, "Home", pages, () => {});
  assert.equal(bqFrame.querySelectorAll("blockquote").length, 1);
  assert.equal(
    bqFrame
      .querySelectorAll("div")
      .filter((d) => d.className?.includes("markdown-alert")).length,
    0,
  );
  assert.match(
    texts(bqFrame.querySelectorAll("blockquote")[0]),
    /A standard quote/,
  );
});

test("code blocks wrap in code-block containers with Copy buttons and clipboard copy feedback", async () => {
  const { markdown } = harness();
  const source =
    '```python\ndef hello():\n    return "world"\n```\n\n    four_space_indented_code()';
  const frame = markdown.render(source, "Home", new Set(), () => {});

  const codeBlocks = frame
    .querySelectorAll("div")
    .filter((d) => d.className === "code-block");
  assert.equal(codeBlocks.length, 2);
  assert.equal(frame.querySelectorAll("pre").length, 2);

  const copyButtons = frame
    .querySelectorAll("button")
    .filter((b) => b.className === "code-copy-btn");
  assert.equal(copyButtons.length, 2);
  assert.equal(copyButtons[0].textContent, "Copy");
  assert.equal(
    copyButtons[0].getAttribute("aria-label"),
    "Copy code to clipboard",
  );

  // Click copy button triggers copied state
  copyButtons[0].handlers.click();
  await Promise.resolve();
  assert.equal(copyButtons[0].textContent, "Copied!");
  assert.ok(copyButtons[0].classList.contains("copied"));
});

test("strikethrough renders del elements and format-callout wraps selected lines with undo", () => {
  const { get, markdown } = harness();

  // Strikethrough syntax in markdown renderer
  const source = "Regular text ~~strikethrough text~~ and **bold** text";
  const frame = markdown.render(source, "Home", new Set(), () => {});
  const delNodes = frame.querySelectorAll("del");
  assert.equal(delNodes.length, 1);
  assert.equal(texts(delNodes[0]), "strikethrough text");

  // format-callout toolbar button
  get("editor").value = "First line\nSecond line";
  get("editor").setSelectionRange(0, 22);
  get("format-callout").handlers.click();
  assert.equal(get("editor").value, "> [!NOTE]\n> First line\n> Second line");

  // Undo restores original text
  get("format-undo").handlers.click();
  assert.equal(get("editor").value, "First line\nSecond line");
});

test("graph view opens, fetches nodes/edges, updates stats, filters nodes and navigates to page", async () => {
  const { context, state, get } = harness();
  let requestedRoute;
  context.api = async (route) => {
    requestedRoute = route;
    if (route === "/api/graph") {
      return {
        nodes: [
          { id: "PageA", title: "Page A", degree: 2, tags: ["science"] },
          { id: "PageB", title: "Page B", degree: 1, tags: ["math"] },
          { id: "PageC", title: "Page C", degree: 1, tags: [] },
        ],
        edges: [
          { source: "PageA", target: "PageB" },
          { source: "PageA", target: "PageC" },
        ],
      };
    }
    if (route.startsWith("/api/page?id=")) {
      return {
        id: "PageB",
        title: "Page B",
        content: "# Page B",
        revision: "r2",
        backlinks: [],
      };
    }
    throw new Error("Unexpected route: " + route);
  };

  // Open graph via header button
  await get("graph-open").handlers.click();
  assert.equal(get("graph-dialog").open, true);
  assert.equal(requestedRoute, "/api/graph");
  assert.match(get("graph-count").textContent, /3 notes · 2 connections/);

  // Filter nodes
  get("graph-filter").value = "science";
  get("graph-filter").handlers.input();
  const graphState = vm.runInContext("graphState", context);
  assert.equal(graphState.filter, "science");

  // Reset view
  get("graph-reset").handlers.click();
  assert.equal(graphState.transform.k, 1);

  // Close graph
  get("graph-close").handlers.click();
  assert.equal(get("graph-dialog").open, false);

  // Open graph via dashboard action
  state.dirty = false;
  await get("dashboard-graph").handlers.click();
  assert.equal(get("graph-dialog").open, true);
  get("graph-close").handlers.click();
});

test("typing [[ suggests ranked pages and keyboard or mouse selection completes the link", () => {
  const { context, state, get } = harness();
  state.pages = [
    { id: "Projects/Wiki/Design" },
    { id: "Home" },
    { id: "Projects/Wiki" },
    { id: "Journal/2026/10/2026-10-11" },
    { id: "Wiki" },
  ];
  assert.equal(context.findLinkQuery("no link here", 12), null);
  assert.equal(context.findLinkQuery("done [[Page]] text", 18), null);
  assert.equal(context.findLinkQuery("line [[Pa\nge", 12), null);
  assert.deepEqual(
    { ...context.findLinkQuery("see [[Wi", 8) },
    { start: 6, query: "Wi" },
  );
  assert.deepEqual(
    [...context.rankLinkPages(state.pages, "wiki")],
    ["Wiki", "Projects/Wiki", "Projects/Wiki/Design"],
  );
  assert.deepEqual(
    [...context.rankLinkPages(state.pages, "proj design")],
    ["Projects/Wiki/Design"],
  );
  assert.deepEqual([...context.rankLinkPages(state.pages, "zzz")], []);

  const editor = get("editor");
  editor.value = "See [[wi";
  editor.setSelectionRange(8, 8);
  editor.handlers.input();
  assert.equal(get("link-suggest").hidden, false);
  assert.equal(get("link-suggest").children.length, 3);
  assert.equal(get("link-suggest").children[0].textContent, "Wiki");

  let prevented = 0;
  const key = (name) =>
    editor.handlers.keydown({
      key: name,
      preventDefault() {
        prevented++;
      },
      stopPropagation() {},
    });
  key("ArrowDown");
  assert.equal(
    get("link-suggest").children[1].className.includes("selected"),
    true,
  );
  key("ArrowUp");
  key("ArrowUp");
  assert.equal(
    get("link-suggest").children[2].className.includes("selected"),
    true,
  );
  key("ArrowDown");
  key("Enter");
  assert.equal(editor.value, "See [[Wiki]]");
  assert.equal(editor.selectionStart, 12);
  assert.equal(get("link-suggest").hidden, true);
  assert.equal(state.dirty, true);

  editor.value = "See [[Pro]] later";
  editor.setSelectionRange(9, 9);
  editor.handlers.input();
  key("Tab");
  assert.equal(editor.value, "See [[Projects/Wiki]] later");

  editor.value = "Go [[home";
  editor.setSelectionRange(9, 9);
  editor.handlers.input();
  const before = prevented;
  key("Escape");
  assert.equal(prevented, before + 1);
  assert.equal(get("link-suggest").hidden, true);
  key("Enter");
  assert.equal(prevented, before + 1);

  editor.value = "Go [[Wiki";
  editor.setSelectionRange(9, 9);
  editor.handlers.input();
  get("link-suggest").children[1].handlers.mousedown({ preventDefault() {} });
  assert.equal(editor.value, "Go [[Projects/Wiki]]");
});

test("journal streak, heat-map classes, and Templates/Journal daily template work with fallbacks", async () => {
  let created = null;
  let templateResponse = {
    id: "Templates/Journal",
    content:
      "# {{date}} ({{weekday}})\nPath: {{path}}\nTitle: {{title}}\n\n## Log\n",
    revision: "t1",
  };
  let failTemplate = false;
  const { context, state, get } = harness();
  context.api = async (path, body) => {
    if (path === "/api/page" && body) {
      created = body;
      return { id: body.id, revision: "r1" };
    }
    if (path === "/api/state") {
      return { pages: state.pages, trash: [], data_dir: "/notes" };
    }
    if (path.startsWith("/api/page?id=Templates%2FJournal")) {
      if (failTemplate) throw new Error("Disk read error");
      return templateResponse;
    }
    if (path.startsWith("/api/page?id=")) {
      return {
        id: decodeURIComponent(path.slice("/api/page?id=".length)),
        title: "2026-10-12",
        content: created ? created.content : "# 2026-10-12 Monday\n\n",
        revision: "r1",
        backlinks: [],
      };
    }
    return {};
  };

  // Verify heat buckets
  assert.equal(context.journalHeat(0), 0);
  assert.equal(context.journalHeat(80), 1);
  assert.equal(context.journalHeat(250), 2);
  assert.equal(context.journalHeat(600), 3);
  assert.equal(context.journalHeat(1500), 4);

  // Heading-only page ("# 2026-10-08 Thursday\n\n" = 23 bytes) should not count
  // toward written streak
  const pages = [
    { id: "Journal/2026/10/2026-10-01", size: 120 },
    { id: "Journal/2026/10/2026-10-02", size: 300 },
    { id: "Journal/2026/10/2026-10-03", size: 700 },
    { id: "Journal/2026/10/2026-10-04", size: 1400 },
    { id: "Journal/2026/10/2026-10-08", size: 23 },
    { id: "Journal/2026/10/2026-10-10", size: 200 },
    { id: "Journal/2026/10/2026-10-11", size: 500 },
  ];
  const stats = context.journalStats(pages, "2026-10-11");
  assert.equal(stats.current, 2);
  assert.equal(stats.longest, 4);
  assert.equal(stats.entries.get("2026-10-08").written, false);
  assert.equal(stats.entries.get("2026-10-08").heat, 1);
  assert.equal(stats.entries.get("2026-10-04").heat, 4);

  state.pages = pages;
  state.journalMonth = new Date(2026, 9, 1);
  context.renderJournal();
  assert.match(get("journal-stats").textContent, /Best: 4d · Month: 6d/);
  const dayButtons = get("journal-days").children;
  const oct4 = dayButtons.find((btn) => btn.dataset.date === "2026-10-04");
  const oct8 = dayButtons.find((btn) => btn.dataset.date === "2026-10-08");
  assert.equal(oct4.classList.contains("heat-4"), true);
  assert.equal(oct8.classList.contains("heat-1"), true);

  // Create new journal entry using Templates/Journal
  state.pages = [...pages, { id: "Templates/Journal", size: 64 }];
  await context.openJournalDate("2026-10-12");
  assert.equal(created.id, "Journal/2026/10/2026-10-12");
  assert.equal(
    created.content,
    "# 2026-10-12 (Monday)\nPath: Journal/2026/10/2026-10-12\nTitle: 2026-10-12\n\n## Log\n",
  );

  // Fallback with visible message when Templates/Journal is empty
  templateResponse = {
    id: "Templates/Journal",
    content: "   \n  ",
    revision: "t2",
  };
  created = null;
  await context.openJournalDate("2026-10-13");
  assert.equal(created.content, "# 2026-10-13 Tuesday\n\n");
  assert.match(
    get("message").textContent,
    /Template "Templates\/Journal" is empty/,
  );

  // Fallback with visible message when loading Templates/Journal fails
  failTemplate = true;
  created = null;
  await context.openJournalDate("2026-10-14");
  assert.equal(created.content, "# 2026-10-14 Wednesday\n\n");
  assert.match(
    get("message").textContent,
    /Could not load "Templates\/Journal" \(Disk read error\)/,
  );
});

test("synchronized split scrolling aligns editor and preview proportionally, suppresses echo loops, and ignores single-pane modes", () => {
  const { context, state, get } = harness();
  const editor = get("editor");
  const preview = get("preview");

  editor.scrollHeight = 1400;
  editor.clientHeight = 400; // max scroll = 1000
  preview.scrollHeight = 2400;
  preview.clientHeight = 400; // max scroll = 2000

  context.setMode("split");
  assert.equal(state.mode, "split");

  // Scroll editor to 25% -> preview scrolls to 25% (500)
  editor.scrollTop = 250;
  editor.handlers.scroll();
  assert.equal(preview.scrollTop, 500);

  // Echoed scroll event on preview at the same targetTop is suppressed and does
  // not overwrite editor
  editor.scrollTop = 260;
  assert.equal(preview.handlers.scroll(), false);
  assert.equal(editor.scrollTop, 260);

  // Genuine scroll on preview to 75% (1500) -> editor scrolls to 75% (750)
  preview.scrollTop = 1500;
  preview.handlers.scroll();
  assert.equal(editor.scrollTop, 750);

  // Clamping at boundaries (0% and 100%)
  editor.scrollTop = 0;
  editor.handlers.scroll();
  assert.equal(preview.scrollTop, 0);
  editor.scrollTop = 1000;
  editor.handlers.scroll();
  assert.equal(preview.scrollTop, 2000);

  // In Edit or Preview mode, scrolling does not mutate the other pane
  context.setMode("edit");
  preview.scrollTop = 123;
  editor.scrollTop = 500;
  assert.equal(editor.handlers.scroll(), false);
  assert.equal(preview.scrollTop, 123);

  // Switching back to Split mode immediately aligns preview to current editor
  // scroll
  context.setMode("split");
  assert.equal(preview.scrollTop, 1000);
});
