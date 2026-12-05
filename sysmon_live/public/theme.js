// Pure theme selection for the Sysmon Live dashboard, tested by
// sysmon_live/test_theme.mjs. Light is the default theme.

export const THEME_STORAGE_KEY = "sysmon.theme";

/** Return the theme to use for a saved value: "dark" only when saved. */
export function resolveTheme(saved) {
  return saved === "dark" ? "dark" : "light";
}

/** Return the other theme. */
export function nextTheme(current) {
  return current === "dark" ? "light" : "dark";
}
