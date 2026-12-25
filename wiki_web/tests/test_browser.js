// Optional real-browser selection and viewport checks; Playwright is test
// tooling only.
const { test } = require("node:test");
const assert = require("node:assert/strict");
const { spawn, spawnSync } = require("node:child_process");
const { once } = require("node:events");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
let chromium;
try {
  ({ chromium } = require(process.env.LEAF_WIKI_PLAYWRIGHT || "playwright"));
} catch (_) {}
const root = path.resolve(__dirname, "../..");

test(
  "real browser selects words in editor/preview and keeps dictionary within desktop/mobile viewports",
  { skip: !chromium, timeout: 30000 },
  async () => {
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), "leaf-browser-"));
    let child,
      browser,
      logs = "";
    try {
      const fixture = spawnSync(
        "luajit",
        [path.join(__dirname, "test_dictionary.lua"), directory],
        { encoding: "utf8" },
      );
      assert.equal(fixture.status, 0, fixture.stdout + fixture.stderr);
      child = spawn("luajit", [
        path.join(root, "wiki_web.lua"),
        "--port",
        "0",
        "--data-dir",
        path.join(directory, "notebook"),
        "--cache-dir",
        path.join(directory, "cache"),
        "--config",
        path.join(directory, "config.json"),
        "--dict-db",
        path.join(directory, "词典.db"),
      ]);
      child.stderr.on("data", (bytes) => {
        logs += bytes;
      });
      const url = await new Promise((resolve, reject) => {
        const timer = setTimeout(
          () => reject(new Error("Server startup timed out: " + logs)),
          5000,
        );
        child.on("error", reject);
        child.on("exit", (code) => {
          clearTimeout(timer);
          reject(new Error("Server exited: " + code + logs));
        });
        child.stdout.on("data", (bytes) => {
          logs += bytes;
          const match = logs.match(/http:\/\/127\.0\.0\.1:\d+/);
          if (match) {
            clearTimeout(timer);
            resolve(match[0]);
          }
        });
      });
      const response = await fetch(url + "/api/page", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          id: "Study",
          content: "# Study\nAn ephemeral bloom.",
          revision: "",
        }),
      });
      assert.equal(response.status, 200);
      const executablePath =
        process.env.PLAYWRIGHT_EXECUTABLE_PATH ||
        (process.platform === "win32"
          ? path.join(
              process.env["ProgramFiles(x86)"],
              "Microsoft/Edge/Application/msedge.exe",
            )
          : undefined);
      browser = await chromium.launch({ headless: true, executablePath });
      const page = await browser.newPage({
        viewport: { width: 1440, height: 1000 },
      });
      const errors = [];
      page.on("pageerror", (error) => errors.push(error.message));
      await page.goto(url);
      await page.locator("#editor").waitFor({ state: "visible" });
      const dashboardEditor = await page.locator("#editor").inputValue();
      await page.locator("#dashboard-open").click();
      await page.waitForFunction(() =>
        document
          .getElementById("dashboard-status")
          .textContent.includes("ready"),
      );
      assert.equal(
        await page.locator("#dashboard-pages-count").innerText(),
        "1",
      );
      assert.equal(
        await page.locator("#dashboard-images-count").innerText(),
        "0",
      );
      for (const width of [1440, 950, 650, 375, 320]) {
        await page.setViewportSize({ width, height: 850 });
        const dashboardBounds = await page
          .locator("#dashboard-dialog")
          .boundingBox();
        assert.ok(
          dashboardBounds.x >= 0 &&
            dashboardBounds.x + dashboardBounds.width <= width,
        );
        assert.ok(
          await page.evaluate(
            () => document.documentElement.scrollWidth <= innerWidth,
          ),
        );
      }
      await page.locator("#dashboard-close").click();
      assert.equal(await page.locator("#editor").inputValue(), dashboardEditor);
      await page.setViewportSize({ width: 1440, height: 1000 });
      const originalEditor = await page.locator("#editor").inputValue();
      await page.locator("#editor").evaluate((editor) => {
        editor.focus();
        const index = editor.value.indexOf("ephemeral");
        editor.setSelectionRange(index, index + 9);
      });
      await page.locator("#format-bold").click();
      assert.match(
        await page.locator("#editor").inputValue(),
        /\*\*ephemeral\*\*/,
      );
      if (
        (await page.locator("#format-status").innerText()).includes(
          "browser’s Undo",
        )
      ) {
        await page
          .locator("#editor")
          .press(process.platform === "darwin" ? "Meta+z" : "Control+z");
      } else await page.locator("#format-undo").click();
      assert.equal(await page.locator("#editor").inputValue(), originalEditor);
      await page
        .locator("#editor")
        .evaluate((editor) =>
          editor.setSelectionRange(editor.value.length, editor.value.length),
        );
      await page.locator("#format-table").click();
      assert.equal(await page.locator("#preview table").count(), 1);
      await page.locator("#format-undo").click();
      assert.equal(await page.locator("#editor").inputValue(), originalEditor);
      await page.locator("#statistics-toggle").click();
      assert.equal(await page.locator("#statistics-words").innerText(), "4");
      assert.equal(await page.locator("#statistics-headings").innerText(), "1");
      assert.equal(await page.locator("#statistics-outgoing").innerText(), "0");
      await page.locator("#statistics-close").click();
      await page.locator("#pin-page").click();
      assert.equal(
        await page.locator("#pin-page").getAttribute("aria-pressed"),
        "true",
      );
      assert.equal(
        await page.locator("#pinned-pages button").innerText(),
        "★ Study",
      );
      assert.equal(
        await page.locator("#recent-pages button").first().innerText(),
        "Study",
      );
      await page.reload();
      await page.locator("#editor").waitFor({ state: "visible" });
      assert.equal(
        await page.locator("#pin-page").getAttribute("aria-pressed"),
        "true",
      );
      assert.equal(await page.locator("#pinned-pages button").count(), 1);
      await page.locator("#pin-page").click();
      assert.equal(
        await page.locator("#pin-page").getAttribute("aria-pressed"),
        "false",
      );
      assert.match(
        await page.locator("#pinned-pages").innerText(),
        /No pinned pages/,
      );
      const beforeOverview = await page.locator("#editor").inputValue();
      await page.locator("#journal-overview-open").click();
      await page.waitForFunction(() =>
        document
          .getElementById("journal-overview-status")
          .textContent.includes("empty days"),
      );
      assert.equal(await page.locator(".journal-entry").count(), 7);
      await page.locator("#journal-overview-mode").selectOption("month");
      await page.waitForFunction(
        () => document.querySelectorAll(".journal-entry").length >= 28,
      );
      assert.ok((await page.locator(".journal-entry").count()) <= 31);
      await page.setViewportSize({ width: 320, height: 850 });
      const overviewBounds = await page
        .locator("#journal-overview-dialog")
        .boundingBox();
      assert.ok(
        overviewBounds.x >= 0 && overviewBounds.x + overviewBounds.width <= 320,
      );
      await page.locator("#journal-overview-close").click();
      assert.equal(await page.locator("#editor").inputValue(), beforeOverview);
      await page.setViewportSize({ width: 1440, height: 1000 });
      await page.locator("#search").fill("ephemeral");
      await page.locator("#save-search").click();
      await page.locator("#saved-search-name").fill("Reading 学习");
      await page.locator('#saved-search-form button[type="submit"]').click();
      assert.equal(
        await page.locator("#saved-search-list .tree-page").innerText(),
        "Reading 学习",
      );
      await page.reload();
      await page.locator("#editor").waitFor({ state: "visible" });
      await page.locator("#saved-search-list .tree-page").click();
      assert.equal(await page.locator("#search").inputValue(), "ephemeral");
      await page.waitForFunction(
        () => document.querySelectorAll("#tree .tree-search-item").length === 1,
      );
      assert.equal(await page.locator("#editor").inputValue(), beforeOverview);
      await page.locator("#search").fill("");
      await page.locator("#editor").evaluate((editor) => {
        editor.focus();
        const index = editor.value.indexOf("ephemeral");
        editor.setSelectionRange(index, index + 9);
      });
      await page.locator("#dictionary-open").click();
      await page.waitForFunction(() =>
        document
          .getElementById("dictionary-status")
          .textContent.includes("Local dictionary"),
      );
      assert.match(
        await page.locator("#dictionary-results").innerText(),
        /Lasting a short time/,
      );
      const panes = await page.locator("#panes").boundingBox();
      const panel = await page.locator("#dictionary-panel").boundingBox();
      assert.ok(
        panel.x >= panes.x + panes.width,
        "Desktop panel should sit beside the editor",
      );
      const screenshots = process.env.LEAF_WIKI_SCREENSHOTS;
      if (screenshots) {
        fs.mkdirSync(screenshots, { recursive: true });
        await page.screenshot({ path: path.join(screenshots, "desktop.png") });
      }
      await page.locator("#dictionary-close").click();
      await page.locator("#preview").evaluate((preview) => {
        const text = preview.querySelector("p").firstChild;
        const index = text.textContent.indexOf("ephemeral");
        const range = document.createRange();
        range.setStart(text, index);
        range.setEnd(text, index + 9);
        const selection = window.getSelection();
        selection.removeAllRanges();
        selection.addRange(range);
      });
      await page.locator("#dictionary-open").click();
      await page.waitForFunction(() =>
        document
          .getElementById("dictionary-status")
          .textContent.includes("Local dictionary"),
      );
      assert.equal(
        await page.locator("#dictionary-word").inputValue(),
        "ephemeral",
      );
      for (const width of [950, 650, 375, 320]) {
        await page.setViewportSize({ width, height: 850 });
        await page.locator("#statistics-toggle").click();
        const statisticsBounds = await page
          .locator("#statistics-panel")
          .boundingBox();
        assert.ok(
          statisticsBounds.x >= 0 &&
            statisticsBounds.x + statisticsBounds.width <= width,
        );
        await page.locator("#statistics-close").click();
        const bounds = await page.locator("#dictionary-panel").boundingBox();
        assert.ok(
          bounds.x >= 0 && bounds.x + bounds.width <= width,
          "Panel outside viewport: " + width,
        );
        const find = await page
          .locator("#dictionary-form button")
          .boundingBox();
        assert.ok(find.height < 50, "Find button wrapped: " + width);
        assert.ok(
          await page.evaluate(
            () => document.documentElement.scrollWidth <= innerWidth,
          ),
          "Horizontal overflow: " + width,
        );
      }
      if (screenshots)
        await page.screenshot({
          path: path.join(screenshots, "mobile.png"),
          fullPage: true,
        });
      await page.locator("#dictionary-word").fill("missing");
      await page.locator("#dictionary-form button").click();
      await page.waitForFunction(() =>
        document
          .getElementById("dictionary-status")
          .textContent.includes("No definition"),
      );
      assert.equal(
        await page.locator("#editor").inputValue(),
        "# Study\nAn ephemeral bloom.",
      );
      await page.locator("#dictionary-word").fill("<script>");
      await page.locator("#dictionary-form button").click();
      await page.waitForFunction(() =>
        document
          .getElementById("dictionary-status")
          .textContent.includes("Local dictionary"),
      );
      assert.match(
        await page.locator("#dictionary-results").innerText(),
        /<img src=x onerror=alert\(1\)>/,
      );
      assert.equal(await page.locator("#dictionary-results img").count(), 0);
      await page.locator("#dictionary-close").click();
      await page.locator("#editor").fill("# Changed\nCurrent text");
      await page.locator("#save").click();
      await page.waitForFunction(() =>
        document.getElementById("save-status").textContent.includes("Saved"),
      );
      await page.locator("#page-history").click();
      await page.locator(".history-entry").first().click();
      await page.waitForFunction(() =>
        document
          .getElementById("history-preview")
          .textContent.includes("ephemeral"),
      );
      for (const width of [1440, 650, 320]) {
        await page.setViewportSize({ width, height: 850 });
        const dialog = await page.locator("#history-dialog").boundingBox();
        assert.ok(
          dialog.x >= 0 && dialog.x + dialog.width <= width,
          "History dialog outside viewport: " + width,
        );
      }
      if (screenshots)
        await page.screenshot({
          path: path.join(screenshots, "history-mobile.png"),
        });
      page.once("dialog", (dialog) => dialog.accept());
      await page.locator("#history-restore").click();
      await page.locator("#history-dialog").waitFor({ state: "hidden" });
      assert.equal(
        await page.locator("#editor").inputValue(),
        "# Study\nAn ephemeral bloom.",
      );
      await page.locator("#page-history").click();
      await page.locator(".history-entry").nth(1).waitFor({ state: "visible" });
      assert.ok((await page.locator(".history-entry").count()) >= 2);
      await page.locator("#history-close").click();
      assert.equal(
        (
          await fetch(url + "/api/page", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({
              id: "Projects/Design",
              content: "# Design",
              revision: "",
            }),
          })
        ).status,
        200,
      );
      await page.reload();
      await page.locator("#editor").waitFor({ state: "visible" });
      await page.keyboard.press("Control+p");
      await page.locator("#switcher-dialog").waitFor({ state: "visible" });
      await page.locator("#switcher-query").pressSequentially("Design");
      assert.equal(await page.locator(".switcher-option").count(), 1);
      for (const width of [1440, 650, 375, 320]) {
        await page.setViewportSize({ width, height: 850 });
        const bounds = await page.locator("#switcher-dialog").boundingBox();
        assert.ok(
          bounds.x >= 0 && bounds.x + bounds.width <= width,
          "Switcher outside viewport: " + width,
        );
      }
      if (screenshots)
        await page.screenshot({
          path: path.join(screenshots, "switcher-mobile.png"),
        });
      await page.locator("#switcher-query").press("Enter");
      await page.locator("#switcher-dialog").waitFor({ state: "hidden" });
      assert.equal(await page.locator("#editor").inputValue(), "# Design");
      await page.locator("#editor").fill("# Design\nAn unsaved thought");
      await page.keyboard.press("Control+p");
      await page.locator("#switcher-query").pressSequentially("Study");
      await page.locator("#switcher-query").press("Enter");
      await page.locator("#switcher-dialog").waitFor({ state: "hidden" });
      assert.equal(
        await page.locator("#editor").inputValue(),
        "# Study\nAn ephemeral bloom.",
      );
      const savedDesign = await (
        await fetch(url + "/api/page?id=Projects%2FDesign")
      ).json();
      assert.equal(savedDesign.content, "# Design\nAn unsaved thought");
      await page.locator("#switcher-open").click();
      await page.locator("#switcher-query").fill("missing");
      assert.match(
        await page.locator("#switcher-status").innerText(),
        /No matching/,
      );
      await page.locator("#switcher-query").press("Escape");
      await page.locator("#switcher-dialog").waitFor({ state: "hidden" });
      await page.locator("#new-page").click();
      await page.locator("#prompt-value").fill("Meetings/Design review");
      await page.locator("#page-template").selectOption("meeting");
      assert.match(
        await page.locator("#template-preview").innerText(),
        /# Design review/,
      );
      assert.match(
        await page.locator("#template-preview").innerText(),
        /## Action items/,
      );
      for (const width of [1440, 650, 320]) {
        await page.setViewportSize({ width, height: 850 });
        const bounds = await page.locator("#prompt-dialog").boundingBox();
        assert.ok(
          bounds.x >= 0 && bounds.x + bounds.width <= width,
          "Template dialog outside viewport: " + width,
        );
      }
      if (screenshots)
        await page.screenshot({
          path: path.join(screenshots, "template-mobile.png"),
        });
      await page.locator('#prompt-form button[type="submit"]').click();
      await page.locator("#prompt-dialog").waitFor({ state: "hidden" });
      await page.waitForFunction(() =>
        document.getElementById("editor").value.includes("## Action items"),
      );
      const meeting = await (
        await fetch(url + "/api/page?id=Meetings%2FDesign%20review")
      ).json();
      assert.match(meeting.content, /# Design review/);
      assert.equal(
        (
          await fetch(url + "/api/page", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({
              id: "Templates/学习",
              content: "# {{title}}\nPath: {{path}}\n## 学习",
              revision: "",
            }),
          })
        ).status,
        200,
      );
      await page.reload();
      await page.locator("#editor").waitFor({ state: "visible" });
      await page.locator("#new-page").click();
      await page.locator("#prompt-value").fill("Notes/新课");
      await page.locator("#page-template").selectOption("page:Templates/学习");
      await page.waitForFunction(() =>
        document
          .getElementById("template-preview")
          .textContent.includes("## 学习"),
      );
      await page.locator('#prompt-form button[type="submit"]').click();
      await page.locator("#prompt-dialog").waitFor({ state: "hidden" });
      await page.waitForFunction(() =>
        document.getElementById("editor").value.includes("## 学习"),
      );
      assert.equal(
        await page.locator("#editor").inputValue(),
        "# 新课\nPath: Notes/新课\n## 学习",
      );
      for (const id of ["Work/One", "Elsewhere/Two"]) {
        assert.equal(
          (
            await fetch(url + "/api/page", {
              method: "POST",
              headers: { "Content-Type": "application/json" },
              body: JSON.stringify({
                id,
                content: "#Work #学习",
                revision: "",
              }),
            })
          ).status,
          200,
        );
      }
      await page.reload();
      await page.locator("#editor").waitFor({ state: "visible" });
      await page.locator("#menu").click();
      await page.locator("#tag-filter").selectOption("work");
      assert.equal(await page.locator("#tree .tree-page").count(), 2);
      await page.locator("#tag-filter").selectOption("学习");
      assert.equal(await page.locator("#tree .tree-page").count(), 2);
      await page.locator("#tag-filter").selectOption("");
      const exportPage = await (
        await fetch(url + "/api/page?id=Notes%2F%E6%96%B0%E8%AF%BE")
      ).json();
      const png = Buffer.from(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a1ioAAAAASUVORK5CYII=",
        "base64",
      );
      const image = await (
        await fetch(
          url + "/api/image?page=" + encodeURIComponent(exportPage.id),
          { method: "POST", body: png },
        )
      ).json();
      const changed = await fetch(url + "/api/page", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          id: exportPage.id,
          content:
            exportPage.content +
            "\n[[Projects/Design]]\n<script>unsafe</script>\n" +
            image.markdown +
            "\n\n| Name | Count |\n| :--- | ---: |\n| **学习** | 123 |\n",
          revision: exportPage.revision,
        }),
      });
      assert.equal(changed.status, 200);
      await page.reload();
      await page.locator("#editor").waitFor({ state: "visible" });
      await page.locator("#attachments-open").click();
      await page.waitForFunction(
        () => document.querySelectorAll(".attachment-row").length > 0,
      );
      assert.match(
        await page.locator("#attachments-results").innerText(),
        /Referenced in current page/,
      );
      await page.waitForFunction(() => {
        const image = document.querySelector(".attachment-row img");
        return image?.complete && image.naturalWidth > 0;
      });
      const attachmentBounds = await page
        .locator("#attachments-dialog")
        .boundingBox();
      assert.ok(
        attachmentBounds.x >= 0 &&
          attachmentBounds.x + attachmentBounds.width <= 375,
      );
      await page.locator("#attachments-close").click();
      await page.locator("#image-options-open").click();
      await page
        .locator("#image-options-caption")
        .fill("Storage architecture · 学习");
      await page.locator("#image-options-width").selectOption("small");
      const imageOptionsBounds = await page
        .locator("#image-options-dialog")
        .boundingBox();
      assert.ok(
        imageOptionsBounds.x >= 0 &&
          imageOptionsBounds.x + imageOptionsBounds.width <= 375,
      );
      await page.locator('#image-options-form button[type="submit"]').click();
      assert.equal(
        await page.locator("#preview .image-caption").innerText(),
        "Storage architecture · 学习",
      );
      await page.locator('[data-mode="preview"]').click();
      const sizedImage = await page
        .locator("#preview .wiki-image")
        .boundingBox();
      assert.ok(sizedImage.width <= 240 && sizedImage.width > 0);
      await page.locator('[data-mode="edit"]').click();
      await page.locator("#export-open").click();
      await page.locator("#export-scope").selectOption("notebook");
      assert.equal(await page.locator("#preview table").count(), 1);
      assert.equal(
        await page
          .locator("#preview td.align-right")
          .evaluate((cell) => getComputedStyle(cell).textAlign),
        "right",
      );
      assert.equal(
        await page
          .locator("#preview .markdown-table")
          .evaluate((node) => getComputedStyle(node).overflowX),
        "auto",
      );
      if (screenshots)
        await page.screenshot({
          path: path.join(screenshots, "export-mobile.png"),
        });
      const downloadEvent = page.waitForEvent("download");
      await page.locator("#export-start").click();
      const download = await downloadEvent;
      assert.equal(download.suggestedFilename(), "LeafWiki.html");
      const htmlFile = path.join(directory, "export.html");
      await download.saveAs(htmlFile);
      const html = fs.readFileSync(htmlFile, "utf8");
      assert.match(html, /data:image\/png;base64,/);
      assert.doesNotMatch(html, /<script[\s>]/i);
      assert.doesNotMatch(html, /\/api\/attachment/);
      assert.match(html, /&lt;script&gt;unsafe/);
      const offline = await browser.newPage();
      await offline.goto(require("node:url").pathToFileURL(htmlFile).href);
      assert.ok((await offline.locator("article").count()) > 1);
      assert.equal(
        await offline
          .locator("img")
          .first()
          .evaluate((image) => image.complete && image.naturalWidth > 0),
        true,
      );
      assert.equal(await offline.locator("script").count(), 0);
      assert.equal(
        await offline.locator(".image-caption").innerText(),
        "Storage architecture · 学习",
      );
      assert.ok(
        (await offline.locator(".wiki-image").boundingBox()).width <= 240,
      );
      assert.equal(await offline.locator("table").count(), 1);
      assert.equal(
        await offline
          .locator("td.align-right")
          .evaluate((cell) => getComputedStyle(cell).textAlign),
        "right",
      );
      const link = offline.locator('article a[href^="#page-"]').first();
      const target = await link.getAttribute("href");
      assert.ok((await offline.locator(target).count()) > 0);
      await offline.close();
      await page.locator("#export-cancel").click();
      await page.locator("#export-open").click();
      await page.locator("#export-scope").selectOption("page");
      const singleEvent = page.waitForEvent("download");
      await page.locator("#export-start").click();
      const single = await singleEvent;
      const singleFile = path.join(directory, "single.html");
      await single.saveAs(singleFile);
      const singleView = await browser.newPage();
      await singleView.goto(require("node:url").pathToFileURL(singleFile).href);
      assert.equal(await singleView.locator("article").count(), 1);
      await singleView.close();
      await page.locator("#export-cancel").click();
      await page.locator("#pin-page").click();
      await page.locator("#folder-open").click();
      await page.locator("#folder-source").fill("Notes");
      await page.locator("#folder-destination").fill("Archive/Notes");
      await page.locator("#folder-preview").click();
      await page.waitForFunction(
        () => !document.getElementById("folder-move").disabled,
      );
      const folderBounds = await page.locator("#folder-dialog").boundingBox();
      assert.ok(
        folderBounds.x >= 0 && folderBounds.x + folderBounds.width <= 375,
      );
      page.once("dialog", (dialog) => dialog.accept());
      await page.locator("#folder-move").click();
      await page.waitForFunction(() =>
        document
          .getElementById("folder-status")
          .textContent.includes("moved and verified"),
      );
      assert.ok(
        fs.existsSync(path.join(directory, "notebook/Archive/Notes/新课.md")),
      );
      assert.match(
        await page.locator("#pinned-pages").innerText(),
        /Archive\/Notes\/新课/,
      );
      await page.locator("#folder-close").click();
      await page.locator("#backup-open").click();
      const backupDownload = page.waitForEvent("download");
      await page.locator("#backup-download").click();
      const downloadedBackup = await backupDownload;
      assert.equal(
        downloadedBackup.suggestedFilename(),
        "LeafWiki-backup.json",
      );
      const backupFile = path.join(directory, "backup.json");
      await downloadedBackup.saveAs(backupFile);
      const backupBundle = JSON.parse(fs.readFileSync(backupFile, "utf8"));
      assert.equal(backupBundle.format, "leaf-wiki-backup");
      assert.ok(
        backupBundle.files.some((file) =>
          file.path.startsWith(".leaf/history/"),
        ),
      );
      await page.locator("#backup-file").setInputFiles(backupFile);
      await page.locator("#backup-validate").click();
      await page.waitForFunction(
        () => !document.getElementById("backup-restore").disabled,
      );
      await page.locator("#backup-name").fill("Restored 学习");
      page.once("dialog", (dialog) => dialog.accept());
      await page.locator("#backup-restore").click();
      await page.waitForFunction(() =>
        document
          .getElementById("backup-status")
          .textContent.includes("restored and verified"),
      );
      assert.ok(
        fs.existsSync(
          path.join(directory, "Restored 学习", "Archive/Notes/新课.md"),
        ),
      );
      const backupBounds = await page.locator("#backup-dialog").boundingBox();
      assert.ok(
        backupBounds.x >= 0 && backupBounds.x + backupBounds.width <= 375,
      );
      await page.locator("#backup-close").click();
      assert.deepEqual(errors, []);
    } finally {
      if (browser) await browser.close();
      if (child && child.exitCode === null) {
        const exit = once(child, "exit");
        child.kill();
        await exit;
      }
      fs.rmSync(directory, { recursive: true, force: true });
    }
  },
);
