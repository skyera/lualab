// =============================================================================
// test_ui.js
// Frontend UI Event Handlers, Navigation & State Machine Test Suite
// =============================================================================

// Execute the real browser event handlers with controlled DOM and API
// responses.
const assert = require("node:assert/strict");
const { test } = require("node:test");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

// -----------------------------------------------------------------------------
// Minimal DOM Mock Implementation
// -----------------------------------------------------------------------------

class Node {
  constructor(tag = "div") {
    this.tagName = tag.toUpperCase();
    this.textContent = "";
    this.value = "";
    this.hidden = false;
    this.children = [];
    this.dataset = {};
    this.handlers = {};
    this.attributes = {};
    const classes = new Set();
    this.classList = {
      toggle: (name, enabled) =>
        enabled ? classes.add(name) : classes.delete(name),
    };
  }

  append(...nodes) {
    for (const node of nodes) {
      node.parent = this;
      this.children.push(node);
    }
  }

  replaceChildren(...nodes) {
    for (const node of this.children) {
      node.parent = null;
    }
    this.children = [];
    this.append(...nodes);
  }

  replaceWith(node) {
    const index = this.parent.children.indexOf(this);
    this.parent.children[index] = node;
    node.parent = this.parent;
    this.parent = null;
  }

  addEventListener(name, handler) {
    this.handlers[name] = handler;
  }

  setAttribute(name, value) {
    this.attributes[name] = String(value);
  }

  removeAttribute(name) {
    delete this.attributes[name];
  }

  scrollIntoView() {}

  querySelectorAll(selector) {
    const matches = (node) =>
      selector
        .split(",")
        .some((part) =>
          part.startsWith(".")
            ? (node.className || "").split(" ").includes(part.slice(1))
            : node.tagName.toLowerCase() === part,
        );
    return this.children.flatMap((node) => [
      ...(matches(node) ? [node] : []),
      ...node.querySelectorAll(selector),
    ]);
  }
}

function harness() {
  const nodes = new Map();
  const get = (id) => {
    if (!nodes.has(id)) {
      nodes.set(id, new Node());
    }
    return nodes.get(id);
  };
  const handlers = {};
  const context = {
    URL,
    URLSearchParams,
    console,
    setTimeout,
    clearTimeout,
    document: {
      activeElement: { tagName: "BODY" },
      getElementById: get,
      createElement: (tag) => new Node(tag),
      createDocumentFragment: () => new Node("fragment"),
      querySelectorAll: () => [],
      querySelector: (selector) =>
        selector === ".review-actions"
          ? get("review-card").querySelectorAll(".review-actions")[0] || null
          : { value: "all" },
      addEventListener: (name, handler) => {
        handlers["document:" + name] = handler;
      },
    },
    window: {
      addEventListener: (name, handler) => {
        handlers[name] = handler;
      },
    },
    localStorage: {
      getItem: () => null,
      setItem() {},
    },
  };
  vm.createContext(context);
  const source = fs.readFileSync(
    path.join(__dirname, "..", "static", "app.js"),
    "utf8",
  );
  // Skip startup network traffic, retaining all functions and actual event
  // listeners.
  vm.runInContext(
    source.slice(
      0,
      source.indexOf("Promise.all([loadDaily(), refreshCounts()])"),
    ),
    context,
  );
  const refreshCounts = context.refreshCounts;
  context.refreshCounts = async () => {};
  const state = vm.runInContext("state", context);
  const key = (keyName, input = false, options = {}) => {
    const event = { key: keyName, preventDefault() {}, ...options };
    (input ? get("query").handlers.keydown : handlers.keydown)(event);
  };
  return { context, state, get, key, refreshCounts };
}

function deferred() {
  let resolve, reject;
  const promise = new Promise((yes, no) => {
    resolve = yes;
    reject = no;
  });
  return { promise, resolve, reject };
}

const card = (id, collection = "web") => ({
  id,
  collection,
  source: "local",
  word: "word-" + id,
  entry: { definitions: ["Meaning " + id], examples: [] },
  note: "",
});

// -----------------------------------------------------------------------------
// Interactive Editing & Review Tests
// -----------------------------------------------------------------------------

test("personal meaning editor saves separately and review reveals it before provider text", async () => {
  const { context, state, get, key } = harness();
  const word = {
    ...card(7),
    study_meaning: "My meaning 学习",
    note: "Mnemonic",
  };
  const mutations = [];
  context.api = async (route, payload) => {
    mutations.push({ route, payload });
    return { saved: true };
  };

  const form = context.meaningForm(word);
  const input = form.querySelectorAll("textarea")[0];
  assert.equal(input.value, "My meaning 学习");
  input.value = "<script>literal own meaning</script>";
  await form.handlers.submit({ preventDefault() {} });
  assert.equal(mutations[0].route, "/api/meaning");
  assert.equal(mutations[0].payload.meaning, input.value);
  assert.equal(word.entry.definitions[0], "Meaning 7");
  assert.equal(word.note, "Mnemonic");

  state.view = "review";
  state.queue = [word];
  state.total = 1;
  context.renderReview();
  assert.equal(
    get("review-card").querySelectorAll(".personal-meaning").length,
    0,
  );

  key(" ");
  assert.equal(
    get("review-card").querySelectorAll(".personal-meaning")[0].textContent,
    input.value,
  );

  input.value = "";
  state.view = "words";
  await form.handlers.submit({ preventDefault() {} });
  assert.equal(word.study_meaning, "");

  state.queue = [{ ...card(8), entry: null }];
  state.revealed = true;
  context.renderReview();
  const add = get("review-card")
    .querySelectorAll("button")
    .find((node) => node.textContent === "Add your meaning");
  add.handlers.click();
  assert.equal(get("review-card").querySelectorAll(".meaning-form").length, 1);
});

test("example editor saves literal text, handles errors, and hides the sentence before review reveal", async () => {
  const { context, state, get, key } = harness();
  const word = {
    ...card(9),
    study_example: "My sentence 学习",
    entry: {
      definitions: ["Meaning"],
      examples: [{ en: "Provider example", zh: "翻译" }],
    },
  };
  const mutations = [];
  context.api = async (route, payload) => {
    mutations.push({ route, payload });
    return { saved: true };
  };

  const result = context.buildResultCard(word);
  const form = result.querySelectorAll(".example-form")[0];
  const input = form.querySelectorAll("textarea")[0];
  assert.equal(input.value, "My sentence 学习");
  input.value = "<script>literal sentence</script>";
  await form.handlers.submit({ preventDefault() {} });
  assert.equal(mutations[0].route, "/api/example");
  assert.equal(mutations[0].payload.example, input.value);
  assert.equal(word.entry.examples[0].en, "Provider example");

  state.view = "review";
  state.queue = [word];
  state.total = 1;
  context.renderReview();
  assert.equal(
    get("review-card").querySelectorAll(".personal-example").length,
    0,
  );

  key(" ");
  assert.equal(
    get("review-card").querySelectorAll(".personal-example")[0].textContent,
    input.value,
  );

  state.words = [word];
  context.renderWords();
  assert.equal(
    get("word-list").querySelectorAll(".personal-example")[0].textContent,
    input.value,
  );

  const edit = get("word-list")
    .querySelectorAll("button")
    .find((node) => node.textContent === "Edit example");
  assert.equal(get("word-list").querySelectorAll(".example-form").length, 0);
  edit.handlers.click();
  const editor = get("word-list").querySelectorAll(".example-form")[0];
  assert.equal(editor.hidden, false);

  context.api = async () => {
    throw new Error("Save failed");
  };
  const previous = word.study_example;
  input.value = "Failed edit";
  await form.handlers.submit({ preventDefault() {} });
  assert.equal(word.study_example, previous);
  assert.equal(form.querySelectorAll("button")[0].disabled, false);
  assert.equal(form.querySelectorAll("span").at(-1).textContent, "Save failed");

  const pending = deferred();
  context.api = async () => pending.promise;
  input.value = "Submitted sentence";
  const saving = form.handlers.submit({ preventDefault() {} });
  input.value = "Later unsaved sentence";
  pending.resolve({ saved: true });
  await saving;
  assert.equal(word.study_example, "Submitted sentence");
  assert.match(
    form.querySelectorAll("span").at(-1).textContent,
    /latest edits/,
  );

  state.restoring = true;
  context.api = async () => {
    throw new Error("Restore should block example writes");
  };
  await form.handlers.submit({ preventDefault() {} });
  assert.equal(word.study_example, "Submitted sentence");

  state.restoring = false;
  state.view = "words";
  context.api = async () => ({ saved: true });
  input.value = "";
  await form.handlers.submit({ preventDefault() {} });
  assert.equal(word.study_example, "");
});

test("statistics render empty and populated histories, ignore stale responses and allow navigation during lookups", async () => {
  const { context, state, get } = harness();
  const empty = {
    saved_words: 0,
    due_cards: 0,
    today_reviews: 0,
    streak: 0,
    recall_rate: null,
    lifetime_reviews: 4,
    period_reviews: 0,
    difficult: [],
    days: Array.from({ length: 30 }, (_, index) => ({
      date: `2026-09-${String(index + 1).padStart(2, "0")}`,
      total: 0,
      recalled: 0,
    })),
  };

  context.renderStatistics(empty);
  assert.equal(get("stats-summary").children.length, 5);
  assert.equal(get("stats-summary").children[4].children[0].textContent, "—");
  assert.equal(get("stats-activity").children.length, 30);

  const populated = {
    ...empty,
    recall_rate: 66.6,
    difficult: [{ word: "<学习>", again: 2, total: 3 }],
  };
  context.renderStatistics(populated);
  assert.equal(get("stats-summary").children[4].children[0].textContent, "67%");
  assert.equal(
    get("stats-difficult").querySelectorAll("h2")[0].textContent,
    "<学习>",
  );

  const first = deferred();
  const second = deferred();
  let calls = 0;
  context.api = async (route) => {
    assert.equal(route, "/api/stats");
    return (++calls === 1 ? first : second).promise;
  };

  state.busy = true;
  const oldLoad = context.showView("stats");
  assert.equal(state.view, "stats");
  assert.equal(get("stats-view").hidden, false);

  await context.showView("search");
  const newLoad = context.showView("stats");
  second.resolve(populated);
  await newLoad;
  first.resolve(empty);
  await oldLoad;
  assert.equal(state.statistics.recall_rate, 66.6);

  context.api = async () => {
    throw new Error("Statistics unavailable");
  };
  await context.showView("stats");
  assert.equal(get("app-message").textContent, "Statistics unavailable");
});

test("review loading blocks mouse and keyboard grading; new queue remains intact", async () => {
  const { context, state, get, key } = harness();
  const due = deferred();
  const reviewed = [];
  context.api = async (route, payload) => {
    if (route.startsWith("/api/session?")) {
      return due.promise;
    }
    reviewed.push(payload.id);
    return {};
  };

  const old = card(1);
  state.queue = [old];
  state.revealed = true;
  const entering = context.showView("review");
  assert.equal(state.reviewLoading, true);
  assert.equal(get("review-card").querySelectorAll("button").length, 0);

  await context.gradeWord(old, 2);
  for (const token of [" ", "ENTER", "Enter", "1", "2", "3", "4"]) {
    key(token);
  }
  assert.deepEqual(reviewed, []);

  due.resolve({ words: [card(2), old] });
  await entering;
  assert.equal(state.reviewLoading, false);

  // Detached old-card callback must also be ignored.
  await context.gradeWord(old, 2);
  assert.deepEqual(reviewed, []);

  key(" "); // Reveal through the real key handler.
  assert.equal(state.revealed, true);

  key("2");
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepEqual(reviewed, [2]);
  assert.deepEqual(
    Array.from(state.queue, (word) => word.id),
    [1],
  );
  assert.equal(state.reviewed, 1);
});

test("review shortcuts ignore modifiers, key repeat and controls", async () => {
  const { context, state, key } = harness();
  const grades = [];
  context.api = async (route, payload) => {
    grades.push(payload);
    return {};
  };
  state.view = "review";
  state.queue = [card(1, "tui"), card(2, "tui")];
  state.total = 2;
  state.revealed = true;
  context.renderReview();
  for (const options of [
    { ctrlKey: true },
    { metaKey: true },
    { altKey: true },
    { repeat: true },
  ]) {
    key("a", false, options);
    key("Enter", false, options);
  }
  const focus = context.document.activeElement;
  for (const tagName of ["INPUT", "TEXTAREA", "SELECT"]) {
    focus.tagName = tagName;
    key("1");
  }
  for (const tagName of ["BUTTON", "A"]) {
    focus.tagName = tagName;
    key("Enter");
    key(" ");
  }
  assert.equal(grades.length, 0);
  key("1");
  assert.equal(grades.length, 1);
  assert.equal(grades[0].remembered, false);
  await new Promise(setImmediate);
  focus.tagName = "BODY";
  key(" ");
  assert.equal(state.revealed, true);
});

test("grading removes by ID and collection even if the queue changes during the request", async () => {
  const { context, state } = harness();
  const grade = deferred();
  context.api = () => grade.promise;
  state.view = "review";
  const word = card(1, "tui");
  state.queue = [word];
  const grading = context.gradeWord(word, 2);
  state.queue = [card(1, "web"), word, card(2)];
  grade.resolve({});
  await grading;
  assert.deepEqual(
    Array.from(state.queue, (item) => [item.id, item.collection]),
    [
      [1, "web"],
      [2, "web"],
    ],
  );
});

test("review load failure and leaving a pending review restore usable state", async () => {
  const { context, state, get } = harness();
  state.queue = [card(1)];
  context.api = async () => {
    throw new Error("offline");
  };
  await context.showView("review");
  assert.equal(state.reviewLoading, false);
  assert.equal(get("app-message").textContent, "offline");
  assert.equal(get("review-card").querySelectorAll("button").length, 1);

  const due = deferred();
  context.api = () => due.promise;
  const pending = context.showView("review");
  await context.showView("search");
  due.resolve({ words: [card(2)] });
  await pending;
  assert.equal(state.view, "search");
  assert.equal(state.reviewLoading, false);
  assert.equal(state.queue[0].id, 1);
});

test("suggestions ignore reversed responses, clears, Escape, errors and view changes", async () => {
  const { context, state, get, key } = harness();
  const requests = [];
  context.api = () => {
    const next = deferred();
    requests.push(next);
    return next.promise;
  };

  get("query").value = "a";
  const first = context.fetchSuggestions("a");
  get("query").value = "ab";
  const second = context.fetchSuggestions("ab");
  requests[1].resolve({ suggestions: [{ word: "about" }] });
  await second;
  requests[0].resolve({ suggestions: [{ word: "apple" }] });
  await first;
  assert.equal(state.suggestions[0].word, "about");

  key("ArrowDown", true);
  assert.equal(state.suggestIndex, 0);
  key("Escape", true);
  assert.equal(get("search-suggest").hidden, true);

  for (const action of ["clear", "escape", "view", "input"]) {
    state.view = "search";
    get("query").value = "old";
    const pending = context.fetchSuggestions("old");
    if (action === "clear") {
      get("query").value = "";
      context.hideSuggestions();
    }
    if (action === "escape") {
      key("Escape", true);
    }
    if (action === "view") {
      await context.showView("words");
    }
    if (action === "input") {
      get("query").value = "new";
      get("query").handlers.input();
      context.hideSuggestions();
    }
    requests.at(-1).resolve({ suggestions: [{ word: "old" }] });
    await pending;
    assert.equal(get("search-suggest").hidden, true, action);
  }

  state.view = "search";
  get("query").value = "a";
  const failed = context.fetchSuggestions("a");
  get("query").value = "ab";
  const current = context.fetchSuggestions("ab");
  requests.at(-1).resolve({ suggestions: [{ word: "about" }] });
  await current;
  requests.at(-2).reject(new Error("old request failed"));
  await failed;
  assert.equal(get("search-suggest").hidden, false);
  assert.equal(state.suggestions[0].word, "about");
});

test("provider playback uses allowed HTTPS media and retains speech fallback", async () => {
  const { context } = harness();
  for (const url of [
    "https://audio.dict.cn/a.mp3",
    "https://dict.youdao.com/dictvoice?audio=hello",
    "http://res.iciba.com/a.mp3",
    "https://tts.iciba.com/a.mp3",
  ]) {
    assert.ok(context.providerAudioUrl(url).startsWith("https://"));
  }
  for (const url of [
    "javascript:alert(1)",
    "https://evil.example/a.mp3",
    "https://iciba.com.evil.example/a.mp3",
    "https://user:pass@audio.dict.cn/a.mp3",
    "https://audio.dict.cn:8443/a.mp3",
    "/local.mp3",
    null,
  ]) {
    assert.equal(context.providerAudioUrl(url), null);
  }

  const audio = [];
  const spoken = [];
  context.pronounceWord = (text) => spoken.push(text);
  context.Audio = class {
    constructor(url) {
      audio.push(url);
    }
    play() {
      return Promise.resolve();
    }
  };

  context.playProverbAudio("http://res.iciba.com/a.mp3", "hello");
  await Promise.resolve();
  assert.deepEqual(audio, ["https://res.iciba.com/a.mp3"]);
  assert.deepEqual(spoken, []);

  context.Audio = class {
    play() {
      return Promise.reject(new Error("unavailable"));
    }
  };
  context.playProverbAudio("https://audio.dict.cn/a.mp3", "fallback");
  await Promise.resolve();
  context.playProverbAudio("https://evil.example/a.mp3", "blocked");
  assert.deepEqual(spoken, ["fallback", "blocked"]);
});

test("review renderers handle empty, web, shared, Unicode and long notes", () => {
  const { context, state, get } = harness();
  context.renderReview();
  assert.ok(get("review-card").children.length);

  for (const collection of ["web", "tui"]) {
    const word = card(1, collection);
    word.note = "学习 <script>text</script> ".repeat(100);
    state.queue = [word];
    state.total = 1;
    state.revealed = false;
    context.renderReview();
    assert.equal(get("review-card").querySelectorAll("button").length, 1);
    state.revealed = true;
    context.renderReview();
    assert.equal(get("review-card").querySelectorAll("button").length, 4);
  }
});

test("All dictionaries keeps Iciba first when results finish out of order or fail", async () => {
  for (const failure of [false, true]) {
    const { context, get } = harness();
    const requests = new Map();
    context.api = (_, payload) => {
      const pending = deferred();
      requests.set(payload.source, pending);
      return pending.promise;
    };

    const searching = context.searchAll("hello");
    assert.equal([...requests.keys()][0], "local");
    const names = () =>
      get("result").children.map(
        (row) => row.querySelectorAll(".source-tag")[0].textContent,
      );
    const expected = [
      "Iciba · 词霸",
      "Local dictionary",
      "dict.cn · 海词",
      "Youdao · 有道",
    ];
    assert.deepEqual(names(), expected);

    for (const source of ["youdao", "local", "dict.cn", "iciba"]) {
      if (source === "iciba" && failure) {
        requests.get(source).reject(new Error("unavailable"));
      } else {
        requests.get(source).resolve({
          word: "hello",
          source,
          entry: { definitions: ["Meaning"] },
        });
      }
      await new Promise((resolve) => setImmediate(resolve));
      assert.deepEqual(names(), expected);
    }
    await searching;
  }
});

test("organization filters and editors retain word identity and safely render labels", async () => {
  const { context, state, get } = harness();
  state.view = "words";
  state.words = [
    { ...card(1, "tui"), folder: "Books", tags: ["Travel", "<tag>"] },
    { ...card(2), folder: "Work", tags: ["verbs"] },
  ];

  const refreshFilters = () =>
    context.refreshOrganizationFilters(
      ["Books", "Work"],
      ["Travel", "<tag>", "verbs"],
    );
  refreshFilters();
  assert.equal(get("word-folder").children.length, 3);
  get("word-folder").value = "books";
  refreshFilters();
  assert.equal(get("word-folder").value, "Books");

  get("word-tag").value = "travel";
  context.renderWords();
  assert.equal(get("word-list").children.length, 1);

  const editor = context.organizationForm(state.words[0]);
  const inputs = editor.querySelectorAll("input");
  inputs[0].value = "Exam";
  inputs[1].value = "verbs, 学习";

  let saved;
  context.api = async (route, payload) => {
    saved = { route, payload };
    return { saved: true };
  };
  await editor.handlers.submit({ preventDefault() {} });
  assert.equal(saved.route, "/api/organize");
  assert.equal(saved.payload.id, 1);
  assert.equal(saved.payload.collection, "tui");
  assert.equal(saved.payload.folder, "Exam");
  assert.deepEqual(Array.from(saved.payload.tags), ["verbs", "学习"]);

  get("word-tag").value = "missing";
  context.renderWords();
  assert.equal(get("words-status").textContent, "0 saved entries");
  assert.notEqual(
    context.organizationKey("École"),
    context.organizationKey("école"),
  );
  assert.equal(
    context.organizationKey("Books"),
    context.organizationKey("books"),
  );
});

test("refreshing My words keeps open and edited editors", async () => {
  const { context, state, get } = harness();
  const list = get("word-list");
  const word = (id, meaning) => ({ ...card(id), study_meaning: meaning });
  const rowOf = (text) =>
    list
      .querySelectorAll(".word-row")
      .find((row) => row.querySelectorAll("h2")[0].textContent === text);
  const press = (row, label) =>
    row
      .querySelectorAll("button")
      .find((node) => node.textContent === label)
      .handlers.click();
  state.words = [word(1, "one"), word(2, "two"), word(3, "three")];
  context.renderWords();
  assert.equal(list.querySelectorAll("form").length, 0);
  press(rowOf("word-1"), "Edit meaning");
  const draft = rowOf("word-1").querySelectorAll("textarea")[0];
  assert.equal(draft.value, "one");
  draft.value = "unsaved draft";
  press(rowOf("word-2"), "Edit meaning");
  press(rowOf("word-2"), "Edit meaning");
  state.words = [word(3, "new three"), word(2, "new two"), word(1, "one")];
  context.renderWords();
  const names = list
    .querySelectorAll("h2")
    .map((node) => node.textContent);
  assert.deepEqual([...names], ["word-3", "word-2", "word-1"]);
  assert.equal(rowOf("word-1").querySelectorAll("textarea")[0], draft);
  const [summary] = rowOf("word-3").querySelectorAll("p");
  assert.equal(summary.textContent, "new three");
  press(rowOf("word-2"), "Edit meaning");
  const fresh = rowOf("word-2").querySelectorAll("textarea")[0];
  assert.equal(fresh.value, "new two");
  get("word-filter").value = "word-3";
  context.renderWords();
  assert.equal(list.querySelectorAll(".word-row").length, 1);
  get("word-filter").value = "";
  context.renderWords();
  assert.equal(rowOf("word-1").querySelectorAll("textarea")[0], draft);
  state.words = [word(2, "two")];
  context.renderWords();
  state.words = [word(1, "one"), word(2, "two")];
  context.renderWords();
  assert.equal(rowOf("word-1").querySelectorAll("textarea").length, 0);
});

test("refreshing loads only the list that is on screen", async () => {
  const { context, state, get, refreshCounts } = harness();
  let calls = [];
  context.api = async (route) => {
    calls.push(route);
    return {
      "/api/counts": { words: 9, due: 4, proverbs: 2, folders: [], tags: [] },
      "/api/words": { words: [card(1)] },
      "/api/proverbs": { proverbs: [] },
    }[route];
  };
  context.renderWords();
  assert.match(get("words-status").textContent, /Loading/);
  await refreshCounts();
  assert.deepEqual(calls, ["/api/counts"]);
  assert.equal(get("word-count").textContent, "9");
  assert.equal(get("due-count").textContent, "4");
  assert.equal(get("proverbs-count").textContent, "2");
  for (const [view, route] of [
    ["words", "/api/words"],
    ["proverbs", "/api/proverbs"],
  ]) {
    calls = [];
    state.view = view;
    await refreshCounts();
    assert.deepEqual(calls.sort(), ["/api/counts", route]);
  }
  assert.equal(get("words-status").textContent, "1 saved entry");
});

test("quotes are fetched on request only and can be deleted", async () => {
  const { context, state, get } = harness();
  const calls = [];
  let proverb = { id: 5, text: "Daily quote", chinese: "每日" };
  context.api = async (route, payload) => {
    calls.push([route, payload]);
    return {
      date: "2026-01-01",
      word: { word: "daily", meaning: "m", example: "" },
      proverb,
      results: [],
      deleted: true,
    };
  };
  await context.loadDaily();
  assert.equal(get("daily-proverb").textContent, "“Daily quote”");
  await context.searchWord("hello", "local");
  await new Promise(setImmediate);
  const isRandom = ([route]) => route.includes("proverb/random");
  assert.equal(calls.filter(isRandom).length, 0);
  assert.equal(calls.some(([route]) => route === "/api/word/random"), false);
  assert.equal(get("daily-word").textContent, "daily");
  proverb = { id: 6, text: "Another", chinese: "" };
  await context.fetchNextProverb();
  assert.equal(calls.at(-1)[1].source, "all");
  assert.equal(get("daily-proverb").textContent, "“Another”");

  state.proverbs = [proverb];
  context.renderProverbs();
  const remove = get("proverb-list")
    .querySelectorAll("button")
    .find((node) => node.textContent === "Delete");
  context.window.confirm = () => false;
  const before = calls.length;
  await remove.handlers.click();
  assert.equal(calls.length, before);
  context.window.confirm = () => true;
  await remove.handlers.click();
  assert.equal(calls[before][0], "/api/proverb/delete");
  assert.equal(calls[before][1].id, 6);
});

test("every word offers the four review grades", async () => {
  const { context, state, get, key } = harness();
  const grades = [];
  context.api = async (route, payload) => {
    grades.push([payload.remembered, payload.grade]);
    return {};
  };
  state.view = "review";
  state.queue = [1, 2, 3, 4, 5].map((id) => card(id));
  state.total = 5;
  for (const name of ["1", "2", "3", "4", " "]) {
    state.revealed = true;
    context.renderReview();
    key(name);
    await new Promise(setImmediate);
  }
  assert.deepEqual(grades, [
    [false, 0],
    [true, 1],
    [true, 2],
    [true, 3],
    [true, 2],
  ]);
  const failing = { ...card(6), review_count: 9, interval_days: 0 };
  assert.equal(context.wordMatchesStatus(failing, "mastered"), false);
});

test("suggestions tell assistive technology which item is active", () => {
  const { context, get, key } = harness();
  const input = get("query").attributes;
  const options = () =>
    get("search-suggest").querySelectorAll(".suggest-item");
  context.renderSuggestions([{ word: "apple" }, { word: "apply" }]);
  assert.equal(input["aria-expanded"], "true");
  for (const option of options()) {
    assert.equal(option.attributes.role, "option");
    assert.equal(option.attributes["aria-selected"], "false");
  }
  key("ArrowDown", true);
  key("ArrowDown", true);
  assert.equal(input["aria-activedescendant"], options()[1].id);
  assert.equal(options()[0].attributes["aria-selected"], "false");
  assert.equal(options()[1].attributes["aria-selected"], "true");
  key("Escape", true);
  assert.equal(input["aria-expanded"], "false");
  assert.equal("aria-activedescendant" in input, false);
});

test("My words shows a page of rows at a time", () => {
  const { context, state, get } = harness();
  const list = get("word-list");
  const rows = () => list.querySelectorAll(".word-row").length;
  const more = () => list.querySelectorAll(".show-more")[0];
  state.words = Array.from({ length: 250 }, (_, index) => card(index + 1));
  context.renderWords();
  assert.equal(rows(), 100);
  assert.equal(get("words-status").textContent, "250 saved entries");
  assert.equal(more().textContent, "Show 100 more of 150");
  more().handlers.click();
  assert.equal(rows(), 200);
  more().handlers.click();
  assert.equal(rows(), 250);
  assert.equal(more(), undefined);
  get("word-filter").value = "word-";
  get("word-filter").handlers.input();
  assert.equal(rows(), 100);
});

test("a card shows and searches the definitions of every source", () => {
  const { context, state, get } = harness();
  const word = {
    ...card(1),
    source: "iciba",
    entry_source: "iciba",
    sources: ["iciba", "dict.cn"],
    other_entries: [
      { source: "dict.cn", entry: { definitions: ["Second source"] } },
    ],
  };
  assert.equal(context.wordMatchesFilter(word, "second").matched, true);
  assert.match(context.describeWord(word, 0), /Iciba.*, dict\.cn/);
  state.view = "review";
  state.queue = [word, { ...card(2), word: "WORD-1" }, card(3)];
  state.total = 3;
  state.revealed = true;
  context.renderReview();
  const text = get("review-card")
    .querySelectorAll("li,.eyebrow")
    .map((node) => node.textContent);
  assert.ok(text.indexOf("Meaning 1") < text.indexOf("Second source"));
  assert.ok(text.includes(context.sourceLabel("dict.cn")));
});

test("review options generate the filtered session URL and lock during loading", async () => {
  const { context, state, get } = harness();
  for (const [id, value] of [
    ["review-mode", "overdue"],
    ["review-limit", "5"],
    ["review-folder", "Books & study"],
    ["review-tag", "学习"],
  ]) {
    get(id).value = value;
    get(id).tagName = id === "review-limit" ? "INPUT" : "SELECT";
    get("review-options").append(get(id));
  }

  const pending = deferred();
  let requested;
  context.api = (route) => {
    requested = route;
    return pending.promise;
  };

  const entering = context.showView("review");
  assert.ok(get("review-options").children.every((node) => node.disabled));

  const query = new URL("http://local" + requested).searchParams;
  assert.equal(query.get("limit"), "5");
  assert.equal(query.get("mode"), "overdue");
  assert.equal(query.get("folder"), "Books & study");
  assert.equal(query.get("tag"), "学习");

  pending.resolve({ words: [card(1)], total_matching: 12 });
  await entering;
  assert.equal(state.total, 1);
  assert.equal(state.sessionMatching, 12);
  assert.match(get("review-progress").textContent, /12 matching words/);
  assert.ok(get("review-options").children.every((node) => !node.disabled));
});

test("restore requires confirmation, rejects invalid files and clears stale review/result IDs", async () => {
  const { context, state, get } = harness();
  const payload = {
    format: "wordbook",
    version: 3,
    web: { words: [], proverbs: [], word_organization: [] },
  };
  const file = {
    size: 100,
    text: async () => JSON.stringify(payload),
  };
  let calls = 0;
  context.api = async () => {
    calls++;
    return { restored: true, web_words: 2, shared_words: 0 };
  };

  context.window.confirm = () => false;
  await context.restoreBackup(file);
  assert.equal(calls, 0);

  await context.restoreBackup({ size: 16777217 });
  assert.match(get("backup-status").textContent, /16 MB/);

  await context.restoreBackup({ size: 1, text: async () => "{bad" });
  assert.equal(calls, 0);

  context.window.confirm = () => true;
  state.queue = [card(1)];
  state.total = 1;
  state.revealed = true;
  await context.restoreBackup(file);
  assert.equal(calls, 1);
  assert.equal(state.queue.length, 0);
  assert.equal(state.revealed, false);
  assert.equal(get("result").hidden, true);
  assert.equal(state.restoring, false);
  assert.match(get("backup-status").textContent, /Restored 2/);
});

test("a pending restore blocks grading and navigation and recovers after failure", async () => {
  const { context, state, get } = harness();
  context.window.confirm = () => true;
  const pending = deferred();
  context.api = () => pending.promise;

  const restoring = context.restoreBackup({
    size: 50,
    text: async () => '{"format":"wordbook","version":1}',
  });
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(state.restoring, true);
  assert.equal(get("restore-button").disabled, true);

  const view = state.view;
  await context.showView("review");
  assert.equal(state.view, view);

  pending.reject(new Error("Invalid backup"));
  await restoring;
  assert.equal(state.restoring, false);
  assert.equal(get("restore-button").disabled, false);
  assert.equal(get("backup-status").textContent, "Invalid backup");
});

test("My words filters by definition/meaning/example/note, filters by status, and sorts entries", () => {
  const { context, state, get } = harness();
  const nowSec = Math.floor(Date.now() / 1000);
  state.words = [
    {
      ...card(1, "web"),
      word: "zeal",
      lookup_count: 2,
      review_count: 0,
      streak: 0,
      due_at: nowSec - 60,
      study_meaning: "great energy or enthusiasm",
      study_example: "She worked with tireless zeal.",
      entry: { definitions: ["fervor for a cause"], examples: [] },
    },
    {
      ...card(2, "tui"),
      word: "alacrity",
      lookup_count: 9,
      review_count: 6,
      interval_days: 21,
      due_at: nowSec + 86400 * 5,
      study_meaning: "",
      note: "cheerful readiness",
      entry: {
        definitions: ["brisk and cheerful readiness"],
        examples: ["She accepted with alacrity."],
      },
    },
    {
      ...card(3, "web"),
      word: "candor",
      lookup_count: 4,
      review_count: 5,
      interval_days: 14,
      due_at: nowSec + 86400 * 2,
      study_meaning: "frankness and honesty",
      entry: {
        definitions: ["the quality of being open and honest"],
        examples: [],
      },
    },
  ];

  const listedWords = () =>
    get("word-list")
      .querySelectorAll("h2")
      .map((node) => node.textContent);

  // Full-text search across definition, note, and personal meaning
  get("word-filter").value = "cheerful";
  context.renderWords();
  assert.deepEqual(listedWords(), ["alacrity"]);
  assert.equal(
    get("word-list").querySelectorAll(".word-match-snippet").length,
    1,
  );

  get("word-filter").value = "fervor";
  context.renderWords();
  assert.deepEqual(listedWords(), ["zeal"]);

  get("word-filter").value = "";

  // Status filters: due, new, mastered, missing-meaning
  get("word-status").value = "due";
  context.renderWords();
  assert.deepEqual(listedWords(), ["zeal"]);

  get("word-status").value = "new";
  context.renderWords();
  assert.deepEqual(listedWords(), ["zeal"]);

  get("word-status").value = "mastered";
  context.renderWords();
  assert.deepEqual(listedWords(), ["alacrity", "candor"]);

  get("word-status").value = "missing-meaning";
  context.renderWords();
  assert.deepEqual(listedWords(), ["alacrity"]);

  get("word-status").value = "";

  // Sorting: alpha, lookups, due, reviews
  get("word-sort").value = "alpha";
  context.renderWords();
  assert.deepEqual(listedWords(), ["alacrity", "candor", "zeal"]);

  get("word-sort").value = "lookups";
  context.renderWords();
  assert.deepEqual(listedWords(), ["alacrity", "candor", "zeal"]);

  get("word-sort").value = "due";
  context.renderWords();
  assert.deepEqual(listedWords(), ["zeal", "candor", "alacrity"]);

  get("word-sort").value = "reviews";
  context.renderWords();
  assert.deepEqual(listedWords(), ["zeal", "candor", "alacrity"]);
});

test("active recall quiz modes mask target word, check answers, and render mastery and forecast stats", () => {
  const { context, state, get } = harness();
  const word = {
    ...card(1, "web"),
    word: "serendipity",
    study_meaning:
      "finding good things by serendipity without looking for them",
    study_example: "Meeting her there was pure serendipity.",
    entry: {
      definitions: ["the occurrence of events by chance in a happy way"],
    },
  };
  state.view = "review";
  state.queue = [word];
  state.total = 1;
  state.revealed = false;

  // Cloze mode masks the target word in the example prompt
  get("review-quiz").value = "cloze";
  context.renderReview();
  const promptText =
    get("review-card").querySelectorAll(".quiz-prompt")[0].textContent;
  assert.equal(promptText, "Meeting her there was pure _____.");
  assert.equal(
    get("review-card").querySelectorAll("h2")[0].textContent,
    "Fill in the blank",
  );

  // Submit correct answer (case-insensitive)
  const form = get("review-card").querySelectorAll("form")[0];
  const input = get("review-card").querySelectorAll("input")[0];
  input.value = "  Serendipity ";
  form.handlers.submit({ preventDefault() {} });
  assert.equal(state.revealed, true);
  assert.equal(state.quizChecked.correct, true);
  assert.match(
    get("review-card").querySelectorAll(".quiz-feedback")[0].textContent,
    /✓ Correct!/,
  );

  // Reverse mode with wrong answer
  state.revealed = false;
  state.quizChecked = null;
  get("review-quiz").value = "reverse";
  context.renderReview();
  assert.equal(
    get("review-card").querySelectorAll("h2")[0].textContent,
    "Guess the word",
  );
  assert.doesNotMatch(
    get("review-card").querySelectorAll(".quiz-prompt")[0].textContent,
    /serendipity/i,
  );
  const reverseForm = get("review-card").querySelectorAll("form")[0];
  const reverseInput = get("review-card").querySelectorAll("input")[0];
  reverseInput.value = "luck";
  reverseForm.handlers.submit({ preventDefault() {} });
  assert.equal(state.revealed, true);
  assert.equal(state.quizChecked.correct, false);
  assert.match(
    get("review-card").querySelectorAll(".quiz-feedback")[0].textContent,
    /✗ Expected “serendipity”/,
  );

  // Dictation mode offers audio button
  state.revealed = false;
  state.quizChecked = null;
  get("review-quiz").value = "dictation";
  context.renderReview();
  assert.equal(
    get("review-card").querySelectorAll("h2")[0].textContent,
    "Audio dictation",
  );

  // Statistics renders mastery and 7-day forecast
  context.renderStatistics({
    saved_words: 10,
    due_cards: 3,
    today_reviews: 4,
    streak: 5,
    lifetime_reviews: 40,
    period_reviews: 20,
    recall_rate: 85,
    mastery: { new: 2, learning: 3, reviewing: 1, mastered: 4 },
    forecast: [
      { date: "2026-10-15", due: 3 },
      { date: "2026-10-16", due: 1 },
      { date: "2026-10-17", due: 0 },
      { date: "2026-10-18", due: 2 },
      { date: "2026-10-19", due: 0 },
      { date: "2026-10-20", due: 4 },
      { date: "2026-10-21", due: 0 },
    ],
    days: [{ date: "2026-10-15", total: 4, recalled: 3 }],
    difficult: [],
  });
  assert.equal(get("stats-mastery").children.length, 4);
  assert.equal(get("stats-forecast").children.length, 7);
  assert.equal(
    get("stats-forecast").children[0].querySelectorAll("time")[0].textContent,
    "Today",
  );
});
