// Which key does what. app.js has the function for each action.

const KEY_ACTIONS = new Map([
  ["j", "openNext"],
  ["k", "openPrevious"],
  ["s", "toggleStar"],
  ["f", "toggleFullArticle"],
  ["o", "openOriginal"],
  ["r", "refresh"],
  ["/", "focusSearch"],
  ["Escape", "closeArticle"],
]);

/**
 * Return the action of a key press, or null. `isBlocked` says that the key
 * belongs to something else, such as a text field or an open dialog.
 */
export function findKeyAction(event, isBlocked = false) {
  if (isBlocked || event.ctrlKey || event.metaKey || event.altKey) {
    return null;
  }
  return KEY_ACTIONS.get(event.key) ?? null;
}
