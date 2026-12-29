// Loads the page behind an article and takes the article out of it.

import { extractContent, findCharset } from "./extract.js";
import { readFailure } from "./requests.js";
import { sanitizeElement } from "./sanitize.js";

function decodePage(contentType, bytes) {
  const charset = findCharset(contentType, bytes);
  try {
    return new TextDecoder(charset).decode(bytes);
  } catch {
    return new TextDecoder().decode(bytes); // the page names no real encoding
  }
}

/** Return the address that relative links in the page start from. */
function findBase(page, pageUrl) {
  const href = page.querySelector("base[href]")?.getAttribute("href") ?? "";
  return URL.canParse(href, pageUrl) ? new URL(href, pageUrl).href : pageUrl;
}

/** Return the safe HTML of the full article, or throw an Error. */
export async function loadFullArticle(id) {
  const response = await fetch("/api/article/page", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ id }),
  });
  if (!response.ok) {
    throw await readFailure(response);
  }
  const bytes = new Uint8Array(await response.arrayBuffer());
  const text = decodePage(response.headers.get("X-Page-Type"), bytes);
  // Scripts do not run and images do not load in a parsed document.
  const page = new DOMParser().parseFromString(text, "text/html");
  const base = findBase(page, response.headers.get("X-Page-Url"));
  const content = extractContent(page.body);
  if (!content) {
    throw new Error("No article was found on this page. It may need "
      + "JavaScript or a subscription; try \"Open original\".");
  }
  const container = document.createElement("div");
  container.append(sanitizeElement(content, base));
  return container.innerHTML;
}
